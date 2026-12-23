// Package software keeps the software catalog and its policies (ADR-0028): a
// managed list of packages, and rules that install, update or remove them on
// the devices of an organization, a site or a device group. A policy is
// applied by creating software jobs through the jobs service; nothing here
// runs on a device itself.
package software

import (
	"context"
	"encoding/json"
	"errors"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Catalog sources.
const (
	SourceWinget = "winget"
	SourceChoco  = "choco"
	SourceApt    = "apt"
	SourceDnf    = "dnf"
	// SourcePrivate is an installer uploaded to the server (ADR-0092).
	SourcePrivate = "private"
	// SourceOffice is a saved Microsoft Office choice (ADR-0105 D9): its
	// identifier is the name the operator gave it and its choices are in
	// OfficeConfig.
	SourceOffice = "office"
)

// Policy scopes and actions.
const (
	ScopeOrg   = "org"
	ScopeSite  = "site"
	ScopeGroup = "group"

	ActionInstall = "install"
	ActionRemove  = "remove"
	ActionUpdate  = "update"
)

// MaxListed is the most catalog entries or policies one list returns.
const MaxListed = 1000

// source is what a catalog source means for a job.
type source struct {
	manager  string
	platform string
	// inventory is the package manager the device's inventory reports, for
	// sources that fit only some Linux devices.
	inventory string
}

var sources = map[string]source{
	SourceWinget: {jobs.ManagerWinget, "windows", ""},
	SourceChoco:  {jobs.ManagerChocolatey, "windows", ""},
	SourceApt:    {jobs.ManagerSystem, "linux", "dpkg"},
	SourceDnf:    {jobs.ManagerSystem, "linux", "rpm"},
	// Office is a Windows-only manager of the software job.
	SourceOffice: {jobs.ManagerOffice, "windows", ""},
}

// Entry is one package in the catalog.
type Entry struct {
	ID                uuid.UUID `json:"id"`
	OrganizationID    uuid.UUID `json:"organizationId"`
	Name              string    `json:"name"`
	Identifier        string    `json:"identifier"`
	Source            string    `json:"source"`
	VersionConstraint string    `json:"versionConstraint"`
	InstallCommand    string    `json:"installCommand"`
	UninstallCommand  string    `json:"uninstallCommand"`
	Notes             string    `json:"notes"`
	Enabled           bool      `json:"enabled"`
	// FileSize, SHA256 and InstallerType describe a private package's file
	// and are empty for the other sources.
	FileSize      int64  `json:"fileSize,omitempty"`
	SHA256        string `json:"sha256,omitempty"`
	InstallerType string `json:"installerType,omitempty"`
	// OfficeConfig is a saved Office choice, set for source "office" only.
	// It never carries the options that lose data (ADR-0105 D9).
	OfficeConfig *office.Request `json:"officeConfig,omitempty"`
	// OfficeODT marks a private .exe as the organization's Office Deployment
	// Tool, the offline fallback of an Office job (WP-O6).
	OfficeODT bool `json:"officeOdt,omitempty"`
	// What a private package records beyond its file (ADR-0119): the
	// installer's arguments, an .exe's uninstall command, the detection rule
	// (empty kind is the program name in the inventory) and who signed it.
	InstallArgs  string     `json:"installArgs,omitempty"`
	UninstallRun string     `json:"uninstallRun,omitempty"`
	DetectKind   string     `json:"detectKind,omitempty"`
	DetectValue  string     `json:"detectValue,omitempty"`
	SignerState  string     `json:"signerState,omitempty"`
	SignerName   string     `json:"signerName,omitempty"`
	CreatedBy    *uuid.UUID `json:"createdBy"`
	CreatedAt    time.Time  `json:"createdAt"`
	UpdatedAt    time.Time  `json:"updatedAt"`

	// filePath is where a private package's file is, relative to the
	// packages directory; it never leaves the server.
	filePath string
}

// EntryInput creates or replaces a catalog entry. The organization is fixed
// once created.
type EntryInput struct {
	OrganizationID    uuid.UUID `json:"organizationId"`
	Name              string    `json:"name"`
	Identifier        string    `json:"identifier"`
	Source            string    `json:"source"`
	VersionConstraint string    `json:"versionConstraint"`
	// InstallCommand and UninstallCommand are notes for technicians; policy
	// runs use EasyRMM's own scripts and never execute them.
	InstallCommand   string `json:"installCommand"`
	UninstallCommand string `json:"uninstallCommand"`
	Notes            string `json:"notes"`
	Enabled          *bool  `json:"enabled"`
	// Office is the choice to save when Source is "office"; the identifier
	// is then the short name the operator gives it.
	Office *office.Request `json:"office,omitempty"`
	// A private entry's install settings (ADR-0119); nil keeps what it has.
	InstallArgs  *string `json:"installArgs,omitempty"`
	UninstallRun *string `json:"uninstallRun,omitempty"`
	DetectKind   *string `json:"detectKind,omitempty"`
	DetectValue  *string `json:"detectValue,omitempty"`
}

// Jobs creates software jobs; *jobs.Service does.
type Jobs interface {
	CreateSoftwareJob(ctx context.Context, c access.Caller, in jobs.SoftwareInput) (*jobs.Job, error)
}

// Service is the catalog and its policies.
type Service struct {
	db    *database.DB
	audit *audit.Logger
	jobs  Jobs
	// packages is the directory private packages are stored in (ADR-0092);
	// empty until UsePackages.
	packages string
	// autoQ feeds the install-on-check-in engine (autoinstall.go); nil until it starts.
	autoQ atomic.Pointer[autoQueue]
}

// New builds the service.
func New(db *database.DB, auditLog *audit.Logger, j Jobs) *Service {
	return &Service{db: db, audit: auditLog, jobs: j}
}

func (in *EntryInput) check() error {
	f := apperr.Fields{}
	in.Name, in.Identifier = strings.TrimSpace(in.Name), strings.TrimSpace(in.Identifier)
	in.VersionConstraint = strings.TrimSpace(in.VersionConstraint)
	in.InstallCommand, in.UninstallCommand = strings.TrimSpace(in.InstallCommand), strings.TrimSpace(in.UninstallCommand)
	in.Notes = strings.TrimSpace(in.Notes)
	f.Check(in.Name != "" && len(in.Name) <= 200, "name", "Enter a name of up to 200 characters.")
	f.Check(len(in.InstallCommand) <= 1000, "installCommand", "Keep the install command under 1000 characters.")
	f.Check(len(in.UninstallCommand) <= 1000, "uninstallCommand", "Keep the uninstall command under 1000 characters.")
	f.Check(len(in.Notes) <= 4000, "notes", "Keep the notes under 4000 characters.")
	if in.Source == SourceOffice {
		in.checkOffice(f)
		return f.Err()
	}
	if in.Source == SourcePrivate {
		// A private entry's file is replaced by uploading, never by editing.
		f.Check(jobs.ValidPrivateName(in.Identifier), "identifier", "Enter the program's name: letters, digits and . _ - + : ( ) and spaces.")
		f.Check(in.VersionConstraint == "" || jobs.ValidVersion(in.VersionConstraint), "versionConstraint", "Enter a version without spaces, such as 1.2.3.")
		return f.Err()
	}
	src, ok := sources[in.Source]
	f.Check(ok, "source", "Choose winget, choco, apt, dnf or Microsoft Office.")
	if ok {
		// The same rules as a software job's request, so that an entry that
		// is saved can always be applied.
		g := apperr.Fields{}
		jobs.Software{Action: jobs.ActionInstall, Manager: src.manager, Package: in.Identifier, Version: in.VersionConstraint}.Check(g)
		for from, to := range map[string]string{"package": "identifier", "version": "versionConstraint"} {
			if msg, bad := g[from]; bad {
				f.Add(to, msg)
			}
		}
	}
	return f.Err()
}

// checkOffice holds a saved Office choice to the job's rules plus the
// unattended rule (ADR-0105 D9): a saved entry is applied by policies with no
// one watching, so it may not close open Office apps (unsaved work is lost)
// or remove other Office versions. The choice is stored in its resolved,
// normalized form, without the saved-from link a job adds.
func (in *EntryInput) checkOffice(f apperr.Fields) {
	f.Check(jobs.ValidPrivateName(in.Identifier), "identifier", "Give the package a short name: letters, digits and . _ - + : ( ) and spaces.")
	f.Check(in.VersionConstraint == "", "versionConstraint", "Pin the Office build in the Office options, not here.")
	if in.Office == nil {
		f.Add("office", "Choose what to install.")
		return
	}
	req := *in.Office
	req.Activation.SavedFrom = ""
	res, err := office.Validate(office.ActionInstall, req, office.Env{Unattended: true})
	if err != nil {
		if e, ok := apperr.As(err); ok {
			for k, v := range e.Fields {
				f.Add(k, v)
			}
		}
		return
	}
	norm := res.Request
	if norm.RemoveOld == "" {
		norm.RemoveOld = office.RemoveNone
	}
	in.Office = &norm
}

// officeJSON is the office_config column's value: null for any other source.
func (in EntryInput) officeJSON() (any, error) {
	if in.Source != SourceOffice || in.Office == nil {
		return nil, nil
	}
	b, err := json.Marshal(in.Office)
	return b, err
}

const entryColumns = `c.id, c.organization_id, c.name, c.identifier, c.source, c.version_constraint, c.install_command,
	c.uninstall_command, c.notes, c.enabled, coalesce(c.file_size, 0), coalesce(c.sha256, ''), coalesce(c.installer_type, ''),
	coalesce(c.file_path, ''), c.created_by, c.created_at, c.updated_at, c.office_config, c.office_odt,
	c.install_args, c.uninstall_run, c.detect_kind, c.detect_value, c.signer_state, c.signer_name`

func scanEntry(row pgx.Row) (*Entry, error) {
	var e Entry
	var cfg []byte
	err := row.Scan(&e.ID, &e.OrganizationID, &e.Name, &e.Identifier, &e.Source, &e.VersionConstraint, &e.InstallCommand,
		&e.UninstallCommand, &e.Notes, &e.Enabled, &e.FileSize, &e.SHA256, &e.InstallerType, &e.filePath, &e.CreatedBy, &e.CreatedAt, &e.UpdatedAt, &cfg, &e.OfficeODT,
		&e.InstallArgs, &e.UninstallRun, &e.DetectKind, &e.DetectValue, &e.SignerState, &e.SignerName)
	if err == nil && len(cfg) > 0 {
		var req office.Request
		if err = json.Unmarshal(cfg, &req); err == nil {
			e.OfficeConfig = &req
		}
	}
	return &e, err
}

func (s *Service) auditEntry(ctx context.Context, tx pgx.Tx, c access.Caller, action string, e *Entry) error {
	d := map[string]any{"name": e.Name, "identifier": e.Identifier, "source": e.Source, "enabled": e.Enabled}
	if e.Source == SourcePrivate {
		d["sha256"], d["fileSize"], d["installerType"], d["version"] = e.SHA256, e.FileSize, e.InstallerType, e.VersionConstraint
		d["officeOdt"] = e.OfficeODT
		d["installArgs"], d["uninstallRun"] = MaskSecrets(e.InstallArgs), MaskSecrets(e.UninstallRun)
		d["detectKind"], d["detectValue"] = e.DetectKind, e.DetectValue
		d["signerState"], d["signerName"] = e.SignerState, e.SignerName
	}
	if e.Source == SourceOffice && e.OfficeConfig != nil {
		d["office"] = e.OfficeConfig
	}
	return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: action, OrganizationID: e.OrganizationID,
		TargetType: "software_catalog", TargetID: e.ID.String(), Outcome: audit.Success, Details: d})
}

func requireManage(c access.Caller, org uuid.UUID) error {
	if c.Principal == nil {
		return apperr.Forbidden()
	}
	return c.Require(rbac.PermSoftwareManage, rbac.Org(org))
}

func duplicate(err error) error {
	if database.IsUniqueViolation(err) {
		return apperr.Conflict("software_duplicate", "That package is already in the catalog, or that policy already exists.")
	}
	return err
}

// CreateEntry adds a package to an organization's catalog.
func (s *Service) CreateEntry(ctx context.Context, c access.Caller, in EntryInput) (*Entry, error) {
	if err := requireManage(c, in.OrganizationID); err != nil {
		return nil, err
	}
	if err := in.check(); err != nil {
		return nil, err
	}
	if in.Source == SourcePrivate {
		return nil, apperr.Invalid("source", "Upload a package to add a private one.")
	}
	enabled := in.Enabled == nil || *in.Enabled
	cfg, err := in.officeJSON()
	if err != nil {
		return nil, err
	}
	var out *Entry
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var id uuid.UUID
		err := tx.QueryRow(ctx, `INSERT INTO software_catalog (organization_id, name, identifier, source, version_constraint,
			install_command, uninstall_command, notes, enabled, created_by, office_config) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11) RETURNING id`,
			in.OrganizationID, in.Name, in.Identifier, in.Source, in.VersionConstraint, in.InstallCommand, in.UninstallCommand,
			in.Notes, enabled, c.Actor.ID, cfg).Scan(&id)
		if err != nil {
			if database.IsForeignKeyViolation(err) {
				return apperr.Invalid("organizationId", "That organization does not exist.")
			}
			return duplicate(err)
		}
		if out, err = scanEntry(tx.QueryRow(ctx, `SELECT `+entryColumns+` FROM software_catalog c WHERE c.id = $1`, id)); err != nil {
			return err
		}
		return s.auditEntry(ctx, tx, c, "software.catalog.create", out)
	})
	return out, err
}

// GetEntry returns one entry the caller may manage.
func (s *Service) GetEntry(ctx context.Context, c access.Caller, id uuid.UUID) (*Entry, error) {
	var out *Entry
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		e, err := scanEntry(tx.QueryRow(ctx, `SELECT `+entryColumns+` FROM software_catalog c WHERE c.id = $1`, id))
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		} else if err != nil {
			return err
		}
		if !c.Can(rbac.PermSoftwareManage, rbac.Org(e.OrganizationID)) {
			return apperr.NotFound()
		}
		out = e
		return nil
	})
	return out, err
}

// ListEntries returns the entries the caller may manage, for one
// organization or (with uuid.Nil) every one.
func (s *Service) ListEntries(ctx context.Context, c access.Caller, org uuid.UUID) ([]*Entry, error) {
	out := []*Entry{}
	if !c.CanAnywhere(rbac.PermSoftwareManage) {
		return out, nil
	}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+entryColumns+` FROM software_catalog c
			WHERE ($1 = '00000000-0000-0000-0000-000000000000'::uuid OR c.organization_id = $1)
			ORDER BY lower(c.name), c.id LIMIT $2`, org, MaxListed)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			e, err := scanEntry(rows)
			if err != nil {
				return err
			}
			if c.Can(rbac.PermSoftwareManage, rbac.Org(e.OrganizationID)) {
				out = append(out, e)
			}
		}
		return rows.Err()
	})
	return out, err
}

// UpdateEntry replaces an entry's settings. Its organization cannot change.
func (s *Service) UpdateEntry(ctx context.Context, c access.Caller, id uuid.UUID, in EntryInput) (*Entry, error) {
	var out *Entry
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		cur, err := scanEntry(tx.QueryRow(ctx, `SELECT `+entryColumns+` FROM software_catalog c WHERE c.id = $1 FOR UPDATE OF c`, id))
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		} else if err != nil {
			return err
		}
		if err := requireManage(c, cur.OrganizationID); err != nil {
			return err
		}
		// A private entry stays private, under the name its file was
		// uploaded as; no other entry becomes one.
		if cur.Source == SourcePrivate {
			in.Source, in.Identifier = SourcePrivate, cur.Identifier
		} else if in.Source == SourcePrivate {
			return apperr.Invalid("source", "Upload a package to add a private one.")
		}
		if err := in.check(); err != nil {
			return err
		}
		// Only a private entry has install settings.
		set := installSettings{}
		if cur.Source == SourcePrivate {
			set = installSettings{cur.InstallArgs, cur.UninstallRun, cur.DetectKind, cur.DetectValue}
			for _, p := range []struct {
				to   *string
				from *string
			}{{&set.args, in.InstallArgs}, {&set.uninstall, in.UninstallRun}, {&set.detectKind, in.DetectKind}, {&set.detectValue, in.DetectValue}} {
				if p.from != nil {
					*p.to = *p.from
				}
			}
			f := apperr.Fields{}
			set.check(f, cur.InstallerType, cur.Identifier)
			if err := f.Err(); err != nil {
				return err
			}
		}
		enabled := cur.Enabled
		if in.Enabled != nil {
			enabled = *in.Enabled
		}
		cfg, err := in.officeJSON()
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE software_catalog SET name = $2, identifier = $3, source = $4, version_constraint = $5,
			install_command = $6, uninstall_command = $7, notes = $8, enabled = $9, office_config = $10, install_args = $11,
			uninstall_run = $12, detect_kind = $13, detect_value = $14 WHERE id = $1`,
			id, in.Name, in.Identifier, in.Source, in.VersionConstraint, in.InstallCommand, in.UninstallCommand, in.Notes, enabled, cfg,
			set.args, set.uninstall, set.detectKind, set.detectValue); err != nil {
			return duplicate(err)
		}
		if out, err = scanEntry(tx.QueryRow(ctx, `SELECT `+entryColumns+` FROM software_catalog c WHERE c.id = $1`, id)); err != nil {
			return err
		}
		return s.auditEntry(ctx, tx, c, "software.catalog.update", out)
	})
	return out, err
}

// DeleteEntry removes an entry and, with it, the policies that use it. A
// private entry's file goes too.
func (s *Service) DeleteEntry(ctx context.Context, c access.Caller, id uuid.UUID) error {
	return s.remove(ctx, c, id, false)
}

// remove deletes an entry; onlyPrivate refuses one of another source.
func (s *Service) remove(ctx context.Context, c access.Caller, id uuid.UUID, onlyPrivate bool) error {
	var removed *Entry
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		cur, err := scanEntry(tx.QueryRow(ctx, `SELECT `+entryColumns+` FROM software_catalog c WHERE c.id = $1 FOR UPDATE OF c`, id))
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		} else if err != nil {
			return err
		}
		if err := requireManage(c, cur.OrganizationID); err != nil {
			return err
		}
		if onlyPrivate && cur.Source != SourcePrivate {
			return apperr.Invalid("id", "That entry is not a private package.")
		}
		if cur.Source == SourcePrivate {
			if err := inUse(ctx, tx, id); err != nil {
				return err
			}
		}
		if _, err := tx.Exec(ctx, `DELETE FROM software_catalog WHERE id = $1`, id); err != nil {
			return err
		}
		if cur.Source == SourcePrivate {
			removed = cur
			return s.auditEntry(ctx, tx, c, "software.package.delete", cur)
		}
		return s.auditEntry(ctx, tx, c, "software.catalog.delete", cur)
	})
	if err == nil && removed != nil {
		// The file goes once the last row naming it is gone.
		s.removeUnreferenced(ctx, removed.filePath)
	}
	return err
}

// inUse refuses to delete a package something still deploys (ADR-0119): a
// policy, a scheduled task or a job that has not finished.
func inUse(ctx context.Context, tx pgx.Tx, id uuid.UUID) error {
	var policies, tasks, runs int
	if err := tx.QueryRow(ctx, `SELECT
		(SELECT count(*) FROM software_policies WHERE catalog_entry_id = $1),
		(SELECT count(*) FROM automations WHERE deleted_at IS NULL AND step -> 'software' ->> 'packageId' = $1::text),
		(SELECT count(*) FROM job_runs r JOIN jobs j ON j.id = r.job_id
			WHERE r.status IN ('queued', 'sent', 'running') AND j.body = $2 AND j.params ->> 'packageId' = $1::text)`,
		id, agentproto.NativePrivateInstall).Scan(&policies, &tasks, &runs); err != nil {
		return err
	}
	var used []string
	for _, u := range []struct {
		n         int
		one, many string
	}{
		{policies, "software policy", "software policies"},
		{tasks, "scheduled task", "scheduled tasks"},
		{runs, "install waiting or running on a device", "installs waiting or running on devices"},
	} {
		switch {
		case u.n == 1:
			used = append(used, "1 "+u.one)
		case u.n > 1:
			used = append(used, strconv.Itoa(u.n)+" "+u.many)
		}
	}
	if len(used) == 0 {
		return nil
	}
	return apperr.Conflict("package_in_use", "This package is used by "+strings.Join(used, ", ")+". Delete or stop them first.")
}

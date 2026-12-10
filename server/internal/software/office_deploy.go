package software

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/officepayload"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Office deployments: one saved Office choice for a scope (organization, site or
// device group), with the source of the files and the switch that installs it on
// computers as they check in. An operator installs it by hand with Install now
// (every computer of the scope, or chosen ones); the switch is off until they
// turn it on. The install is the Office software job (jobs.ManagerOffice), so the
// device script, its pre-checks and the audit trail are the ones that already exist.

// Deployment is an Office deployment.
type Deployment struct {
	ID             uuid.UUID      `json:"id"`
	OrganizationID uuid.UUID      `json:"organizationId"`
	Name           string         `json:"name"`
	Scope          string         `json:"scope"`
	SiteID         *uuid.UUID     `json:"siteId"`
	SiteName       string         `json:"siteName"`
	GroupID        *uuid.UUID     `json:"groupId"`
	GroupName      string         `json:"groupName"`
	Config         office.Request `json:"config"`
	// Source is "microsoft" or "easyrmm".
	Source      string `json:"source"`
	AutoInstall bool   `json:"autoInstall"`
	Enabled     bool   `json:"enabled"`
	// KMSKey is the volume key an install writes for a volume product (the published GVLK); empty for
	// Microsoft 365, which signs in.
	KMSKeys              map[string]string `json:"kmsKeys,omitempty"`
	LastInstalledAt      *time.Time        `json:"lastInstalledAt"`
	LastInstalledDevices *int              `json:"lastInstalledDevices"`
	CreatedAt            time.Time         `json:"createdAt"`
	UpdatedAt            time.Time         `json:"updatedAt"`
	// Payload is the state of the server's copy of the files, for the "easyrmm" source.
	Payload *PayloadStatus `json:"payload,omitempty"`
}

// PayloadStatus is how far the server's copy of the files is.
type PayloadStatus struct {
	State      string `json:"state"`
	Build      string `json:"build"`
	TotalBytes int64  `json:"totalBytes"`
	DoneBytes  int64  `json:"doneBytes"`
	Error      string `json:"error,omitempty"`
}

// DeploymentInput creates or replaces a deployment.
type DeploymentInput struct {
	Name        string         `json:"name"`
	Scope       string         `json:"scope"`
	SiteID      *uuid.UUID     `json:"siteId"`
	GroupID     *uuid.UUID     `json:"groupId"`
	Config      office.Request `json:"config"`
	AutoInstall *bool          `json:"autoInstall"`
	Enabled     *bool          `json:"enabled"`
}

// scopeCheck holds a scope and its site and group to the table's shape.
func scopeCheck(f apperr.Fields, scope string, site, group **uuid.UUID) {
	switch scope {
	case ScopeOrg:
		*site, *group = nil, nil
	case ScopeSite:
		*group = nil
		f.Check(*site != nil && **site != uuid.Nil, "siteId", "Choose a site.")
	case ScopeGroup:
		f.Check(*site != nil && **site != uuid.Nil, "siteId", "Choose the group's site.")
		f.Check(*group != nil && **group != uuid.Nil, "groupId", "Choose a device group.")
	default:
		f.Add("scope", "Choose organization, site or group.")
	}
}

// check validates the input and makes the saved config: an unattended install, as a saved choice must be
// (it closes no app and removes no other Office), with the licence terms accepted.
func (in *DeploymentInput) check() error {
	f := apperr.Fields{}
	in.Name = strings.TrimSpace(in.Name)
	f.Check(in.Name != "" && len(in.Name) <= 200, "name", "Enter a name of up to 200 characters.")
	scopeCheck(f, in.Scope, &in.SiteID, &in.GroupID)
	in.Config.CloseApps, in.Config.RemoveOld = false, office.RemoveNone
	in.Config.Activation.SavedFrom = ""
	if in.Config.Source == office.SourceMicrosoft {
		in.Config.Source = ""
	}
	if _, err := office.Validate(office.ActionInstall, in.Config, office.Env{Unattended: true}); err != nil {
		if e, ok := apperr.As(err); ok {
			for k, v := range e.Fields {
				f.Add(k, v)
			}
		} else {
			return err
		}
	}
	return f.Err()
}

func (d *Deployment) source() string {
	if d.Config.Source == office.SourceEasyRMM {
		return office.SourceEasyRMM
	}
	return office.SourceMicrosoft
}

func (d *Deployment) resource() rbac.Resource {
	if d.SiteID != nil {
		return rbac.Site(d.OrganizationID, *d.SiteID)
	}
	return rbac.Org(d.OrganizationID)
}

const deploymentColumns = `d.id, d.organization_id, d.name, d.scope, d.site_id, coalesce(s.name, ''), d.group_id, coalesce(g.name, ''),
	d.config, d.source, d.auto_install, d.enabled, d.last_installed_at, d.last_installed_devices, d.created_at, d.updated_at`

const deploymentFrom = ` FROM office_deployments d LEFT JOIN sites s ON s.id = d.site_id LEFT JOIN device_groups g ON g.id = d.group_id`

func scanDeployment(row pgx.Row) (*Deployment, error) {
	var d Deployment
	var cfg []byte
	if err := row.Scan(&d.ID, &d.OrganizationID, &d.Name, &d.Scope, &d.SiteID, &d.SiteName, &d.GroupID, &d.GroupName,
		&cfg, &d.Source, &d.AutoInstall, &d.Enabled, &d.LastInstalledAt, &d.LastInstalledDevices, &d.CreatedAt, &d.UpdatedAt); err != nil {
		return nil, err
	}
	if err := json.Unmarshal(cfg, &d.Config); err != nil {
		return nil, err
	}
	d.KMSKeys = volumeKeys(d.Config)
	return &d, nil
}

// volumeKeys are the published KMS client keys of the volume products in the request: what an install writes into
// the Office Deployment Tool's configuration so that the product can find a KMS host. They are not secrets.
func volumeKeys(r office.Request) map[string]string {
	if r.Activation.Mode != office.ModeKMS {
		return nil
	}
	out := map[string]string{}
	for _, id := range r.Products {
		if k, ok := office.GVLKs[id]; ok {
			out[id] = k
		}
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func (s *Service) auditDeployment(ctx context.Context, tx pgx.Tx, c access.Caller, action string, d *Deployment, extra map[string]any) error {
	det := map[string]any{"name": d.Name, "scope": d.Scope, "source": d.source(), "products": d.Config.Products,
		"channel": d.Config.Channel, "activation": d.Config.Activation.Mode, "autoInstall": d.AutoInstall, "enabled": d.Enabled}
	for k, v := range extra {
		det[k] = v
	}
	e := audit.Event{Actor: c.Actor, Action: action, OrganizationID: d.OrganizationID, TargetType: "office_deployment",
		TargetID: d.ID.String(), Outcome: audit.Success, Details: det}
	if d.SiteID != nil {
		e.SiteID = *d.SiteID
	}
	return s.audit.Write(ctx, tx, e)
}

func (s *Service) loadDeployment(ctx context.Context, tx pgx.Tx, id uuid.UUID, lock bool) (*Deployment, error) {
	q := `SELECT ` + deploymentColumns + deploymentFrom + ` WHERE d.id = $1`
	if lock {
		q += ` FOR UPDATE OF d`
	}
	d, err := scanDeployment(tx.QueryRow(ctx, q, id))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return d, err
}

// payloadStatuser reports (and starts) the server's copy of the files for a request: *jobs.Service does.
type payloadStatuser interface {
	OfficePayloadFor(ctx context.Context, req office.Request, retry bool) (*officepayload.Payload, error)
}

// withPayload fills the state of the server's copy of the files, and starts keeping it.
func (s *Service) withPayload(ctx context.Context, d *Deployment, retry bool) {
	if d.source() != office.SourceEasyRMM {
		return
	}
	ps, ok := s.jobs.(payloadStatuser)
	if !ok {
		return
	}
	p, err := ps.OfficePayloadFor(ctx, d.Config, retry)
	switch {
	case err != nil:
		d.Payload = &PayloadStatus{State: officepayload.StateFailed, Error: apperrMessage(err)}
	case p != nil:
		d.Payload = &PayloadStatus{State: p.State, Build: p.Build, TotalBytes: p.TotalBytes, DoneBytes: p.DoneBytes, Error: p.Error}
	}
}

func apperrMessage(err error) string {
	if e, ok := apperr.As(err); ok {
		for _, v := range e.Fields {
			return v
		}
		return e.Message
	}
	return err.Error()
}

// CreateDeployment saves a deployment. A deployment from EasyRMM's own copy starts downloading the files to the
// server at once, which is the "Create package" step.
func (s *Service) CreateDeployment(ctx context.Context, c access.Caller, org uuid.UUID, in DeploymentInput) (*Deployment, error) {
	if c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	if err := in.check(); err != nil {
		return nil, err
	}
	if err := requirePolicy(c, org, in.SiteID); err != nil {
		return nil, err
	}
	cfg, _ := json.Marshal(in.Config)
	var out *Deployment
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var id uuid.UUID
		src := office.SourceMicrosoft
		if in.Config.Source == office.SourceEasyRMM {
			src = office.SourceEasyRMM
		}
		err := tx.QueryRow(ctx, `INSERT INTO office_deployments (organization_id, name, scope, site_id, group_id, config, source, auto_install, enabled, created_by, updated_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $10) RETURNING id`,
			org, in.Name, in.Scope, in.SiteID, in.GroupID, cfg, src, in.AutoInstall != nil && *in.AutoInstall, in.Enabled == nil || *in.Enabled, c.Actor.ID).Scan(&id)
		if err != nil {
			return deploymentErr(err)
		}
		if out, err = s.loadDeployment(ctx, tx, id, false); err != nil {
			return err
		}
		return s.auditDeployment(ctx, tx, c, "software.office_deployment.create", out, nil)
	})
	if err == nil {
		s.withPayload(ctx, out, false)
	}
	return out, err
}

// deploymentErr turns the table's constraints into sentences.
func deploymentErr(err error) error {
	if database.IsUniqueViolation(err) {
		return apperr.Conflict("office_deployment_name", "Another Office deployment of this organization has that name.")
	}
	return scopeErr(err)
}

// UpdateDeployment replaces a deployment's settings.
func (s *Service) UpdateDeployment(ctx context.Context, c access.Caller, id uuid.UUID, in DeploymentInput) (*Deployment, error) {
	if err := in.check(); err != nil {
		return nil, err
	}
	cfg, _ := json.Marshal(in.Config)
	var out *Deployment
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		cur, err := s.loadDeployment(ctx, tx, id, true)
		if err != nil {
			return err
		}
		if err := requirePolicy(c, cur.OrganizationID, cur.SiteID); err != nil {
			return err
		}
		if err := requirePolicy(c, cur.OrganizationID, in.SiteID); err != nil {
			return err
		}
		auto, enabled := cur.AutoInstall, cur.Enabled
		if in.AutoInstall != nil {
			auto = *in.AutoInstall
		}
		if in.Enabled != nil {
			enabled = *in.Enabled
		}
		src := office.SourceMicrosoft
		if in.Config.Source == office.SourceEasyRMM {
			src = office.SourceEasyRMM
		}
		if _, err := tx.Exec(ctx, `UPDATE office_deployments SET name = $2, scope = $3, site_id = $4, group_id = $5, config = $6, source = $7,
			auto_install = $8, enabled = $9, updated_by = $10 WHERE id = $1`,
			id, in.Name, in.Scope, in.SiteID, in.GroupID, cfg, src, auto, enabled, c.Actor.ID); err != nil {
			return deploymentErr(err)
		}
		// A changed choice is a different install: what the check-in engine remembers about it starts again.
		if _, err := tx.Exec(ctx, `DELETE FROM auto_install_state WHERE kind = 'office' AND ref_id = $1`, id); err != nil {
			return err
		}
		if out, err = s.loadDeployment(ctx, tx, id, false); err != nil {
			return err
		}
		return s.auditDeployment(ctx, tx, c, "software.office_deployment.update", out, nil)
	})
	if err == nil {
		s.withPayload(ctx, out, false)
	}
	return out, err
}

// DeleteDeployment removes a deployment. The Office it installed stays.
func (s *Service) DeleteDeployment(ctx context.Context, c access.Caller, id uuid.UUID) error {
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		cur, err := s.loadDeployment(ctx, tx, id, true)
		if err != nil {
			return err
		}
		if err := requirePolicy(c, cur.OrganizationID, cur.SiteID); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM auto_install_state WHERE kind = 'office' AND ref_id = $1`, id); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM office_deployments WHERE id = $1`, id); err != nil {
			return err
		}
		return s.auditDeployment(ctx, tx, c, "software.office_deployment.delete", cur, nil)
	})
}

// GetDeployment returns one deployment the caller may manage.
func (s *Service) GetDeployment(ctx context.Context, c access.Caller, id uuid.UUID) (*Deployment, error) {
	var out *Deployment
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		d, err := s.loadDeployment(ctx, tx, id, false)
		if err != nil {
			return err
		}
		if !c.Can(rbac.PermSoftwareManage, d.resource()) {
			return apperr.NotFound()
		}
		out = d
		return nil
	})
	if err == nil {
		s.withPayload(ctx, out, false)
	}
	return out, err
}

// ListDeployments returns the deployments the caller may manage, for one organization or (uuid.Nil) every one.
func (s *Service) ListDeployments(ctx context.Context, c access.Caller, org uuid.UUID) ([]*Deployment, error) {
	out := []*Deployment{}
	if !c.CanAnywhere(rbac.PermSoftwareManage) {
		return out, nil
	}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+deploymentColumns+deploymentFrom+`
			WHERE ($1 = '00000000-0000-0000-0000-000000000000'::uuid OR d.organization_id = $1)
			ORDER BY lower(d.name), d.id LIMIT $2`, org, MaxListed)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			d, err := scanDeployment(rows)
			if err != nil {
				return err
			}
			if c.Can(rbac.PermSoftwareManage, d.resource()) {
				out = append(out, d)
			}
		}
		return rows.Err()
	})
	if err == nil {
		for _, d := range out {
			s.withPayload(ctx, d, false)
		}
	}
	return out, err
}

// DeploymentDevice is how one computer of a deployment's scope stands.
type DeploymentDevice struct {
	DeviceID uuid.UUID `json:"deviceId"`
	Name     string    `json:"name"`
	SiteID   uuid.UUID `json:"siteId"`
	// Status is compliant (the products are installed), pending (an install would change it) or blocked.
	Status string `json:"status"`
	Note   string `json:"note,omitempty"`
	// Attempts and NextAttemptAt are the check-in engine's memory of the computer.
	Attempts      int        `json:"attempts"`
	NextAttemptAt *time.Time `json:"nextAttemptAt"`
	LastAttemptAt *time.Time `json:"lastAttemptAt"`
	// Running is true while an install job of the deployment is open on the computer.
	Running bool `json:"running"`
}

// scopeDevice is a computer in a scope.
type scopeDevice struct {
	id        uuid.UUID
	name      string
	org, site uuid.UUID
}

// officeScopeDevices lists the Windows computers with an agent in the scope.
func officeScopeDevices(ctx context.Context, tx pgx.Tx, org uuid.UUID, site, group *uuid.UUID) ([]scopeDevice, error) {
	rows, err := tx.Query(ctx, `SELECT d.id, d.name, d.organization_id, d.site_id FROM devices d
		WHERE d.organization_id = $1 AND ($2::uuid IS NULL OR d.site_id = $2) AND ($3::uuid IS NULL OR d.device_group_id = $3)
			AND d.platform = 'windows' AND d.agent_public_key IS NOT NULL AND NOT d.quick_assist
		ORDER BY d.name, d.id`, org, site, group)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []scopeDevice
	for rows.Next() {
		var d scopeDevice
		if err := rows.Scan(&d.id, &d.name, &d.org, &d.site); err != nil {
			return nil, err
		}
		out = append(out, d)
	}
	return out, rows.Err()
}

// DeploymentDevices lists the computers of the deployment's scope and where each stands.
func (s *Service) DeploymentDevices(ctx context.Context, c access.Caller, id uuid.UUID) ([]DeploymentDevice, error) {
	out := []DeploymentDevice{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		d, err := s.loadDeployment(ctx, tx, id, false)
		if err != nil {
			return err
		}
		if !c.Can(rbac.PermSoftwareManage, d.resource()) {
			return apperr.NotFound()
		}
		devs, err := officeScopeDevices(ctx, tx, d.OrganizationID, d.SiteID, d.GroupID)
		if err != nil {
			return err
		}
		ids := make([]uuid.UUID, 0, len(devs))
		for _, v := range devs {
			if c.Can(rbac.PermSoftwareManage, rbac.Site(v.org, v.site)) {
				ids = append(ids, v.id)
			}
		}
		present, total, err := officePresent(ctx, tx, ids, d.Config)
		if err != nil {
			return err
		}
		blocked, err := officeBlocked(ctx, tx, ids, d.ID)
		if err != nil {
			return err
		}
		mem, err := autoMemory(ctx, tx, ids, "office", d.ID)
		if err != nil {
			return err
		}
		for _, v := range devs {
			if !slices.Contains(ids, v.id) {
				continue
			}
			dd := DeploymentDevice{DeviceID: v.id, Name: v.name, SiteID: v.site}
			dec := EvaluateOffice(ActionInstall, d.Config, present[v.id], total)
			dd.Status = dec.Status
			if dec.Action != nil && blocked[v.id] != "" {
				dd.Status, dd.Note = StatusBlocked, blocked[v.id]
			}
			if m, ok := mem[v.id]; ok {
				dd.Attempts, dd.NextAttemptAt, dd.LastAttemptAt, dd.Running = m.attempts, m.next, m.last, m.running
				if dd.Note == "" && dec.Action != nil {
					dd.Note = m.note
				}
			}
			out = append(out, dd)
		}
		return nil
	})
	return out, err
}

// InstallResult is what Install now did.
type InstallResult struct {
	// Devices is how many computers got a job; Compliant how many already had the products; Blocked how many were left out
	// because their last unattended run was refused or is still going.
	Devices   int        `json:"devices"`
	Compliant int        `json:"compliant"`
	Blocked   int        `json:"blocked"`
	JobID     *uuid.UUID `json:"jobId"`
}

// InstallDeployment installs the deployment on the computers of its scope that lack it, or on the chosen ones
// (deviceIDs, which must be in the scope), as the caller. It is the "Install now" button, and it clears what the
// check-in engine remembers about those computers so that a computer that gave up is tried again.
func (s *Service) InstallDeployment(ctx context.Context, c access.Caller, id uuid.UUID, deviceIDs []uuid.UUID) (*InstallResult, error) {
	var d *Deployment
	var chosen []uuid.UUID
	var present map[uuid.UUID]int
	var total int
	var blocked map[uuid.UUID]string
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		if d, err = s.loadDeployment(ctx, tx, id, false); err != nil {
			return err
		}
		if !c.Can(rbac.PermSoftwareManage, d.resource()) {
			return apperr.NotFound()
		}
		devs, err := officeScopeDevices(ctx, tx, d.OrganizationID, d.SiteID, d.GroupID)
		if err != nil {
			return err
		}
		for _, v := range devs {
			if len(deviceIDs) > 0 && !slices.Contains(deviceIDs, v.id) {
				continue
			}
			if c.Can(rbac.PermSoftwareManage, rbac.Site(v.org, v.site)) {
				chosen = append(chosen, v.id)
			}
		}
		if len(deviceIDs) > 0 && len(chosen) != len(deviceIDs) {
			return apperr.Invalid("deviceIds", "Every computer must be a Windows computer with an agent in the deployment's scope that you may manage.")
		}
		if present, total, err = officePresent(ctx, tx, chosen, d.Config); err != nil {
			return err
		}
		blocked, err = officeBlocked(ctx, tx, chosen, d.ID)
		return err
	})
	if err != nil {
		return nil, err
	}
	if !d.Enabled {
		return nil, apperr.Conflict("office_deployment_disabled", "Turn the deployment on before installing it.")
	}
	res := &InstallResult{}
	var todo []uuid.UUID
	for _, dev := range chosen {
		dec := EvaluateOffice(ActionInstall, d.Config, present[dev], total)
		switch {
		case dec.Action == nil:
			res.Compliant++
		case blocked[dev] != "" && len(deviceIDs) == 0:
			// A computer the operator names is tried again; a whole scope leaves the blocked ones alone.
			res.Blocked++
		default:
			todo = append(todo, dev)
		}
	}
	if len(todo) > 0 {
		req := d.Config
		req.Activation.SavedFrom = d.ID.String()
		job, err := s.jobs.CreateSoftwareJob(ctx, c, jobs.SoftwareInput{DeviceIDs: todo,
			Software: jobs.Software{Action: string(office.ActionInstall), Manager: jobs.ManagerOffice, Office: &req}, Unattended: true})
		if err != nil {
			return nil, err
		}
		res.JobID, res.Devices = &job.ID, len(todo)
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `DELETE FROM auto_install_state WHERE kind = 'office' AND ref_id = $1 AND device_id = ANY ($2)`, d.ID, todo); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE office_deployments SET last_installed_at = now(), last_installed_devices = $2, updated_by = $3 WHERE id = $1`,
			d.ID, res.Devices, c.Actor.ID); err != nil {
			return err
		}
		return s.auditDeployment(ctx, tx, c, "software.office_deployment.install", d,
			map[string]any{"devices": res.Devices, "compliant": res.Compliant, "blocked": res.Blocked, "chosen": len(deviceIDs) > 0})
	})
	return res, err
}

// PrepareDeployment starts the download of the deployment's Office files to the server again, after it failed. It is
// the "Try again" of the package step.
func (s *Service) PrepareDeployment(ctx context.Context, c access.Caller, id uuid.UUID) (*Deployment, error) {
	var out *Deployment
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		d, err := s.loadDeployment(ctx, tx, id, false)
		if err != nil {
			return err
		}
		if err := requirePolicy(c, d.OrganizationID, d.SiteID); err != nil {
			return err
		}
		out = d
		return nil
	})
	if err == nil {
		s.withPayload(ctx, out, true)
	}
	return out, err
}

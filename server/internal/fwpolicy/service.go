package fwpolicy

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
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/fwcatalog"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Request is what a backend builds a job from.
type Request struct {
	Device   *devices.Device
	Spec     Spec
	Resolved []Resolved
	// Ports are the computer's ports the policy was resolved on.
	Ports   HostPorts
	SpecSha string
	// Change is set for an apply: the revertible change the job opens (it asks for the preview made earlier).
	Change *jobs.ChangeRef
}

// Backend is one platform's firewall module: the Linux firewall module and
// the Windows firewall module register themselves. The server never builds
// host scripts here.
type Backend interface {
	// ReadPerm is what a preview needs (device.view on Windows, script.run on Linux).
	ReadPerm() rbac.Permission
	// Ports reports the computer's real SSH and RDP ports, as the module last read them.
	Ports(ctx context.Context, c access.Caller, d *devices.Device) (HostPorts, error)
	// PreviewJob starts the read-only job whose result the module's recorder hands to RecordPreview.
	PreviewJob(ctx context.Context, c access.Caller, r Request) (*jobs.Job, error)
	// ApplyJob starts the job that arms the change and applies the policy.
	ApplyJob(ctx context.Context, c access.Caller, r Request) (*jobs.Job, error)
	// UndoJob starts the job that takes a kept policy away again (it too behind keep-or-revert).
	UndoJob(ctx context.Context, c access.Caller, d *devices.Device, kept changes.Change) (*jobs.Job, error)
}

// Service holds the wizard's rules.
type Service struct {
	db       *database.DB
	changes  *changes.Service
	backends map[string]Backend
	now      func() time.Time
}

// New builds the service.
func New(db *database.DB, ch *changes.Service) *Service {
	return &Service{db: db, changes: ch, backends: map[string]Backend{}, now: time.Now}
}

// RegisterBackend sets the module that serves a platform (fwcatalog.Linux or Windows).
func (s *Service) RegisterBackend(platform string, b Backend) { s.backends[platform] = b }

func (s *Service) backend(d *devices.Device) (Backend, error) {
	b, ok := s.backends[d.Platform]
	if !ok {
		return nil, apperr.Conflict("not_available", "The firewall policy is not available for this kind of computer.")
	}
	return b, nil
}

// Previewed is the answer to a preview request: the job that reads the
// computer, and what the apply will need to quote.
type Previewed struct {
	OpID    uuid.UUID `json:"opId"`
	SpecSha string    `json:"specSha"`
	Spec    Spec      `json:"spec"`
	Job     *jobs.Job `json:"job"`
}

// Preview checks the specification and starts the read of the computer. The
// computer's result is stored by RecordPreview.
func (s *Service) Preview(ctx context.Context, c access.Caller, device uuid.UUID, in Spec) (*Previewed, error) {
	d, err := devices.Lookup(ctx, s.db, c, device)
	if err != nil {
		return nil, err
	}
	b, err := s.backend(d)
	if err != nil {
		return nil, err
	}
	if err := c.Require(b.ReadPerm(), rbac.Site(d.OrganizationID, d.SiteID)); err != nil {
		return nil, err
	}
	if in.OpID == uuid.Nil {
		return nil, apperr.Invalid("opId", "The preview needs an operation ID.")
	}
	spec, resolved, ports, sha, err := s.prepare(ctx, c, d, b, in)
	if err != nil {
		return nil, err
	}
	j, err := b.PreviewJob(ctx, c, Request{Device: d, Spec: spec, Resolved: resolved, Ports: ports, SpecSha: sha})
	if err != nil {
		return nil, err
	}
	return &Previewed{OpID: spec.OpID, SpecSha: sha, Spec: spec, Job: j}, nil
}

// prepare normalizes a specification and resolves it on the computer's real ports.
func (s *Service) prepare(ctx context.Context, c access.Caller, d *devices.Device, b Backend, in Spec) (Spec, []Resolved, HostPorts, string, error) {
	spec, err := Normalize(in, d.Platform)
	if err != nil {
		return Spec{}, nil, HostPorts{}, "", err
	}
	var ports HostPorts
	if needsHostPorts(spec) {
		if ports, err = b.Ports(ctx, c, d); err != nil {
			return Spec{}, nil, HostPorts{}, "", err
		}
	}
	resolved, err := Resolve(spec, d.Platform, ports)
	if err != nil {
		return Spec{}, nil, HostPorts{}, "", err
	}
	return spec, resolved, ports, SpecSha(spec, resolved), nil
}

func needsHostPorts(s Spec) bool {
	for _, sv := range s.Services {
		if e, ok := fwcatalog.Get(sv.ID); ok && e.Resolve != "" {
			return true
		}
	}
	return false
}

// RecordPreview stores a computer's preview of a specification, in the
// transaction of the job's result. The module's recorder calls it with the
// operation, the hash it was sent and the preview the computer built.
func (s *Service) RecordPreview(ctx context.Context, tx pgx.Tx, device, opID uuid.UUID, specSha string, spec, preview json.RawMessage) error {
	if !json.Valid(preview) {
		return jobs.RefusedResult("the preview is not valid JSON")
	}
	tag, err := tx.Exec(ctx, `INSERT INTO device_changes (id, organization_id, site_id, device_id, module, kind, status, spec, spec_sha, preview, previewed_at)
		SELECT $1, d.organization_id, d.site_id, d.id, $3, 'manual', 'previewed', $4, $5, $6, now() FROM devices d WHERE d.id = $2
		ON CONFLICT (id) DO UPDATE SET spec = $4, spec_sha = $5, preview = $6, previewed_at = now()
		WHERE device_changes.status = 'previewed' AND device_changes.device_id = $2`,
		opID, device, Module, spec, specSha, preview)
	if err != nil {
		return err
	}
	if tag.RowsAffected() == 0 {
		return jobs.RefusedResult("this operation ID was used already")
	}
	return nil
}

// Preview as the computer reports it: only what the server itself checks.
type hostPreview struct {
	Refusals []finding `json:"refusals"`
	Unparsed []struct {
		ID string `json:"id"`
	} `json:"unparsed"`
	ExistingAllows []struct {
		ID      string `json:"id"`
		Offered bool   `json:"offered"`
	} `json:"existingAllows"`
	Bridges  []json.RawMessage `json:"bridges"`
	Sessions []struct {
		Protocol string `json:"protocol"`
		Port     string `json:"port"`
		From     string `json:"from"`
		Covered  bool   `json:"covered"`
	} `json:"sessions"`
}

type finding struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

// Apply arms and applies a previewed policy. The step-up is the API's; the
// typed computer name, the preview, its age and its hash are checked here.
func (s *Service) Apply(ctx context.Context, c access.Caller, device, opID uuid.UUID, specSha, confirm string) (*jobs.Job, error) {
	d, err := devices.Lookup(ctx, s.db, c, device)
	if err != nil {
		return nil, err
	}
	b, err := s.backend(d)
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDeviceHarden, rbac.Site(d.OrganizationID, d.SiteID)); err != nil {
		return nil, err
	}
	if !nameMatches(confirm, d.Name) {
		return nil, apperr.Invalid("confirm", "Type the computer's name to confirm.")
	}
	ch, err := s.changes.Get(ctx, c, device, opID)
	if errors.Is(err, apperr.ErrNotFound) || (err == nil && (ch.Module != Module || ch.Status != changes.StatusPreviewed)) {
		return nil, apperr.Conflict(changes.CodePreviewRequired, "Preview the policy first: nothing is applied that was not shown.")
	}
	if err != nil {
		return nil, err
	}
	if ch.PreviewedAt == nil || ch.Preview == nil || s.now().Sub(*ch.PreviewedAt) > changes.PreviewValid {
		return nil, apperr.Conflict(changes.CodePreviewRequired, "The preview is out of date. Preview it again.")
	}
	var stored Spec
	if err := json.Unmarshal(ch.Spec, &stored); err != nil {
		return nil, err
	}
	stored.OpID = opID
	spec, resolved, ports, sha, err := s.prepare(ctx, c, d, b, stored)
	if err != nil {
		return nil, err
	}
	if sha != specSha || sha != ch.SpecSha {
		return nil, apperr.Conflict("spec_changed", "The policy or this computer's ports changed since the preview. Preview it again.")
	}
	if err := checkPreview(spec, ch.Preview); err != nil {
		return nil, err
	}
	return b.ApplyJob(ctx, c, Request{
		Device: d, Spec: spec, Resolved: resolved, Ports: ports, SpecSha: sha,
		Change: &jobs.ChangeRef{
			OpID: opID, Module: Module, WindowSeconds: spec.RevertMinutes * 60,
			Spec: ch.Spec, SpecSha: sha, NeedPreview: true,
		},
	})
}

// checkPreview refuses what the preview said must stop an apply, and what the
// specification did not acknowledge, whatever the console sent.
func checkPreview(spec Spec, raw json.RawMessage) error {
	var p hostPreview
	if err := json.Unmarshal(raw, &p); err != nil {
		return apperr.Conflict(changes.CodePreviewRequired, "The preview cannot be read. Preview it again.")
	}
	if len(p.Refusals) > 0 {
		return apperr.Conflict(p.Refusals[0].Code, p.Refusals[0].Message)
	}
	for _, sess := range p.Sessions {
		if !sess.Covered {
			return apperr.Conflict("would_cut_session", "An open session ("+sess.Protocol+" port "+sess.Port+" from "+sess.From+
				") would be cut. Allow its address, or have it end first.")
		}
	}
	var missing []string
	for _, u := range p.Unparsed {
		if !slices.Contains(spec.Acknowledged, u.ID) {
			missing = append(missing, u.ID)
		}
	}
	if len(missing) > 0 {
		return apperr.Conflict("unacknowledged_rules", "Some existing rules could not be read. Acknowledge each one first: "+strings.Join(missing, ", "))
	}
	offered := map[string]bool{}
	for _, e := range p.ExistingAllows {
		offered[e.ID] = e.Offered
	}
	for _, k := range spec.Keep {
		if k.Disable && !offered[k.Ref] {
			return apperr.Invalid("keep", "The rule "+k.Ref+" cannot be disabled here.")
		}
		if _, ok := offered[k.Ref]; !ok {
			return apperr.Invalid("keep", "The rule "+k.Ref+" is not in the preview.")
		}
	}
	if !spec.VirtualNetworks && len(p.Bridges) > 0 && !slices.Contains(spec.Acknowledged, AckVirtualNetworks) {
		return apperr.Conflict("unacknowledged_rules", "Virtual networks on this computer would lose DHCP and DNS. Acknowledge that first.")
	}
	return nil
}

func nameMatches(confirm, name string) bool {
	return strings.EqualFold(strings.TrimSpace(confirm), strings.TrimSpace(name))
}

// State is what the console shows of a computer's policy.
type State struct {
	// Available is false when no module serves the computer's platform.
	Available bool `json:"available"`
	// Current is the kept policy, with what the host recorded of it (HostState).
	Current *changes.Change `json:"current"`
	// Open is the computer's open change of any module, if there is one.
	Open *changes.Change `json:"open"`
	// Recent are the computer's last policy changes, newest first.
	Recent []changes.Change `json:"recent"`
}

// Get reads a computer's policy: the kept one, the open change, and the recent ones.
func (s *Service) Get(ctx context.Context, c access.Caller, device uuid.UUID) (*State, error) {
	d, err := devices.Lookup(ctx, s.db, c, device)
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDeviceView, rbac.Site(d.OrganizationID, d.SiteID)); err != nil {
		return nil, err
	}
	list, err := s.changes.List(ctx, c, device)
	if err != nil {
		return nil, err
	}
	st := &State{Recent: []changes.Change{}}
	// The newest preview comes first: the wizard reads it from here, and List leaves previewed rows out.
	pv, err := s.changes.PreviewOf(ctx, c, device, Module)
	if err != nil {
		return nil, err
	}
	if pv != nil {
		st.Recent = append(st.Recent, *pv)
	}
	_, st.Available = s.backends[d.Platform]
	for i := range list {
		ch := list[i]
		if ch.Open && st.Open == nil {
			st.Open = &ch
		}
		if ch.Module != Module {
			continue
		}
		st.Recent = append(st.Recent, ch)
		if ch.Status == changes.StatusKept && st.Current == nil {
			st.Current = &ch
		}
	}
	return st, nil
}

// Ports reads the ports a computer really uses for SSH and Remote Desktop,
// as its module last reported them. Nothing is ever guessed: a computer that
// has not reported has empty lists, and the console says so.
func (s *Service) Ports(ctx context.Context, c access.Caller, device uuid.UUID) (*HostPorts, error) {
	d, err := devices.Lookup(ctx, s.db, c, device)
	if err != nil {
		return nil, err
	}
	b, err := s.backend(d)
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDeviceView, rbac.Site(d.OrganizationID, d.SiteID)); err != nil {
		return nil, err
	}
	p, err := b.Ports(ctx, c, d)
	if err != nil {
		return nil, err
	}
	if p.SSH == nil {
		p.SSH = []string{}
	}
	if p.RDP == nil {
		p.RDP = []string{}
	}
	return &p, nil
}

// Undo takes the kept policy away. It needs the computer's name typed; the
// API asks for a step-up first.
func (s *Service) Undo(ctx context.Context, c access.Caller, device uuid.UUID, confirm string) (*jobs.Job, error) {
	d, err := devices.Lookup(ctx, s.db, c, device)
	if err != nil {
		return nil, err
	}
	b, err := s.backend(d)
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDeviceHarden, rbac.Site(d.OrganizationID, d.SiteID)); err != nil {
		return nil, err
	}
	if !nameMatches(confirm, d.Name) {
		return nil, apperr.Invalid("confirm", "Type the computer's name to confirm.")
	}
	st, err := s.Get(ctx, c, device)
	if err != nil {
		return nil, err
	}
	if st.Open != nil {
		return nil, apperr.Conflict(changes.CodeRevertPending, "This computer has a change that is not yet kept. Keep it or revert it first.")
	}
	if st.Current == nil {
		return nil, apperr.Conflict("no_policy", "This computer has no kept firewall policy to undo.")
	}
	return b.UndoJob(ctx, c, d, *st.Current)
}

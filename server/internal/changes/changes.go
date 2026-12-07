// Package changes keeps the server's record of revertible changes to a
// computer (package CH of the firewall, SSH and AD CS plan, section 2.5).
//
// A change is armed on the host before anything is altered: the host saves
// what it will change and sets a timer that puts it back unless someone keeps
// the change. The host is the authority; its record and lock allow one open
// change per computer, across modules. This package is the server's early
// gate for that rule (jobs asks it before it creates a write job), the
// console's view of the host's record, and the sender of the keep, revert and
// status jobs. The modules own their scripts and agent actions; they register
// here how to build those three jobs and which of their actions are writes.
package changes

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"slices"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// States of a change. Armed and reverting are the open ones.
const (
	StatusPreviewed    = "previewed"
	StatusArmed        = "armed"
	StatusKept         = "kept"
	StatusReverting    = "reverting"
	StatusReverted     = "reverted"
	StatusRevertFailed = "revert_failed"
	StatusRefused      = "refused"
	StatusUndone       = "undone"
	StatusUnknown      = "unknown"
)

// ActionOpen is the action of a job that opens a change: always a write.
const ActionOpen = ""

// Codes of the refusals.
const (
	// CodeRevertPending refuses a write while the computer has an open change.
	CodeRevertPending = "revert_pending"
	// CodePreviewRequired refuses an apply without a fresh preview of the same specification.
	CodePreviewRequired = "preview_required"
)

// Windows of a change, in seconds: the default for a change a person keeps,
// the default for one the server keeps by itself, and the limits.
const (
	DefaultWindow   = 600
	RoundTripWindow = 180
	MinWindow       = 60
	MaxWindow       = 1800
	// PreviewValid is how long a preview allows its apply.
	PreviewValid = 15 * time.Minute
	// settleAfter is how long past the host's deadline the server first reads the host's record; retry is the
	// wait between later reads (a read that fails to land is tried again soon, not in an hour).
	settleAfter = 2 * time.Minute
	retry       = 5 * time.Minute
	// ExpireAfter is how long past its deadline an open change may wait for the host's word. After that the
	// server stops waiting: the change becomes unknown, which no longer blocks the computer, and one last read is sent.
	ExpireAfter = 20 * time.Minute
	tick        = 5 * time.Second
	// recentChanges is how many closed changes a computer's list shows.
	recentChanges = 20
)

// Module is a module that opens changes. Its three builders return the job
// for one change on the computer; none of them is a gated write.
type Module struct {
	// Name is the change's module (device_changes.module).
	Name string
	// Perm is what keeping and reverting the change needs on the computer.
	Perm rbac.Permission
	// Keep makes the change permanent on the host (quick lane, native).
	Keep func(Change) jobs.NativeJob
	// Revert puts the change back now.
	Revert func(Change) jobs.NativeJob
	// Status reads the host's record of the change without altering it.
	Status func(Change) jobs.NativeJob
}

// Blocker says why another subsystem's open operation forbids a change on a
// computer (an empty reason: none). Hyper-V's operation records register one.
type Blocker func(ctx context.Context, tx pgx.Tx, device uuid.UUID) (reason string, err error)

// Change is one row of device_changes.
type Change struct {
	ID              uuid.UUID       `json:"id"`
	OrganizationID  uuid.UUID       `json:"organizationId"`
	SiteID          uuid.UUID       `json:"siteId"`
	DeviceID        uuid.UUID       `json:"deviceId"`
	Module          string          `json:"module"`
	Kind            string          `json:"kind"`
	Status          string          `json:"status"`
	Open            bool            `json:"open"`
	Spec            json.RawMessage `json:"spec"`
	SpecSha         string          `json:"specSha"`
	Preview         json.RawMessage `json:"preview"`
	PreviewedAt     *time.Time      `json:"previewedAt"`
	ApplyJobID      *uuid.UUID      `json:"applyJobId"`
	KeepJobID       *uuid.UUID      `json:"keepJobId"`
	WindowSeconds   int             `json:"windowSeconds"`
	ArmedAt         *time.Time      `json:"armedAt"`
	HostDeadline    *time.Time      `json:"hostDeadline"`
	HostState       json.RawMessage `json:"hostState"`
	AlreadyReverted bool            `json:"alreadyReverted"`
	CreatedBy       *uuid.UUID      `json:"createdBy"`
	CreatedAt       time.Time       `json:"createdAt"`
	KeptBy          *uuid.UUID      `json:"keptBy"`
	KeptAt          *time.Time      `json:"keptAt"`
	ClosedAt        *time.Time      `json:"closedAt"`
	// Deadline is when the host puts the change back: its own deadline once it has reported, else the arming time
	// and the window (the server's clock, for display).
	Deadline *time.Time `json:"deadline"`
}

const columns = `c.id, c.organization_id, c.site_id, c.device_id, c.module, c.kind, c.status, c.spec, c.spec_sha, c.preview,
	c.previewed_at, c.apply_job_id, c.keep_job_id, c.window_seconds, c.armed_at, c.host_deadline, c.host_state,
	c.already_reverted, c.created_by, c.created_at, c.kept_by, c.kept_at, c.closed_at`

func scan(row pgx.Row) (*Change, error) {
	var c Change
	err := row.Scan(&c.ID, &c.OrganizationID, &c.SiteID, &c.DeviceID, &c.Module, &c.Kind, &c.Status, &c.Spec, &c.SpecSha,
		&c.Preview, &c.PreviewedAt, &c.ApplyJobID, &c.KeepJobID, &c.WindowSeconds, &c.ArmedAt, &c.HostDeadline, &c.HostState,
		&c.AlreadyReverted, &c.CreatedBy, &c.CreatedAt, &c.KeptBy, &c.KeptAt, &c.ClosedAt)
	if err != nil {
		return nil, err
	}
	c.Open = c.Status == StatusArmed || c.Status == StatusReverting
	switch {
	case c.HostDeadline != nil:
		c.Deadline = c.HostDeadline
	case c.ArmedAt != nil:
		d := c.ArmedAt.Add(time.Duration(c.WindowSeconds) * time.Second)
		c.Deadline = &d
	}
	return &c, nil
}

// Service is the device-change record.
type Service struct {
	db    *database.DB
	jobs  *jobs.Service
	audit *audit.Logger
	log   *slog.Logger
	now   func() time.Time
	wake  chan struct{}
	// returnedAt is when a returned agent last had its overdue change read early (AgentReturned).
	returnedMu sync.Mutex
	returnedAt map[uuid.UUID]time.Time

	mu       sync.RWMutex
	writes   map[string][]string
	modules  map[string]Module
	blockers []Blocker
}

// New builds the service and sets it as the jobs' device-change gate. Hardening's
// apply and undo are gated from the start.
func New(db *database.DB, js *jobs.Service, auditLog *audit.Logger, log *slog.Logger) *Service {
	s := &Service{
		db: db, jobs: js, audit: auditLog, log: log, now: time.Now, wake: make(chan struct{}, 1),
		writes:  map[string][]string{jobs.KindHardening: {jobs.HardeningApply, jobs.HardeningUndo}},
		modules: map[string]Module{},
	}
	js.SetChangeHook(s)
	return s
}

// RegisterWrites lists the actions of a job kind that the gate refuses while a
// change is open. A module calls it while the server starts, for every write of
// its kind, whether or not the write opens a change of its own.
func (s *Service) RegisterWrites(kind string, actions ...string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.writes[kind] = append(s.writes[kind], actions...)
}

// RegisterModule tells the service how to keep, revert and read a module's changes.
func (s *Service) RegisterModule(m Module) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.modules[m.Name] = m
}

// AddBlocker adds a subsystem whose open operations also forbid a change. See the join with Hyper-V's operation
// records in ADR-0101 (the keep-or-revert contract) and ADR-0099 section 1b.
func (s *Service) AddBlocker(b Blocker) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.blockers = append(s.blockers, b)
}

func (s *Service) module(name string) (Module, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	m, ok := s.modules[name]
	return m, ok
}

// Gate refuses a write of the given kind and action while the computer has an
// open change, or a registered blocker names an open operation. It runs in the
// transaction that creates the job. Reads and unregistered actions pass.
func (s *Service) Gate(ctx context.Context, tx pgx.Tx, device uuid.UUID, kind, action string) error {
	s.mu.RLock()
	gated := action == ActionOpen || slices.Contains(s.writes[kind], action)
	blockers := slices.Clone(s.blockers)
	s.mu.RUnlock()
	if !gated {
		return nil
	}
	var module string
	var deadline *time.Time
	err := tx.QueryRow(ctx, `SELECT module, coalesce(host_deadline, armed_at + make_interval(secs => window_seconds))
		FROM device_changes WHERE device_id = $1 AND status IN ('armed', 'reverting')`, device).Scan(&module, &deadline)
	switch {
	case err == nil:
		return revertPending(module, deadline)
	case !errors.Is(err, pgx.ErrNoRows):
		return err
	}
	for _, b := range blockers {
		reason, err := b(ctx, tx, device)
		if err != nil {
			return err
		}
		if reason != "" {
			return apperr.Conflict(CodeRevertPending, reason)
		}
	}
	return nil
}

func revertPending(module string, deadline *time.Time) *apperr.Error {
	msg := "This computer has a change (" + module + ") that is not yet kept. Keep it or revert it first."
	if deadline != nil {
		msg += " It goes back by itself at " + deadline.UTC().Format("15:04") + " UTC unless it is kept."
	}
	return apperr.Conflict(CodeRevertPending, msg)
}

// Open records a change as armed, in the transaction that creates its job. It
// takes a preview made earlier when ref asks for one.
func (s *Service) Open(ctx context.Context, tx pgx.Tx, c access.Caller, device uuid.UUID, ref jobs.ChangeRef) error {
	if _, ok := s.module(ref.Module); !ok {
		return fmt.Errorf("changes: module %q is not registered", ref.Module)
	}
	if ref.OpID == uuid.Nil {
		return apperr.Invalid("opId", "The change needs an operation ID.")
	}
	window := ref.WindowSeconds
	if window == 0 {
		window = DefaultWindow
		if ref.RoundTrip {
			window = RoundTripWindow
		}
	}
	if window < MinWindow || window > MaxWindow {
		return apperr.Invalid("windowSeconds", fmt.Sprintf("The window is %d to %d seconds.", MinWindow, MaxWindow))
	}
	kind := "manual"
	if ref.RoundTrip {
		kind = "roundtrip"
	}
	spec := ref.Spec
	if len(spec) == 0 {
		spec = json.RawMessage(`{}`)
	}
	var creator *uuid.UUID
	if !c.IsSystem() && c.Actor.ID != uuid.Nil {
		creator = &c.Actor.ID
	}
	var status string
	var dev uuid.UUID
	var sha string
	var previewed *time.Time
	err := tx.QueryRow(ctx, `SELECT status, device_id, spec_sha, previewed_at FROM device_changes WHERE id = $1 FOR UPDATE`, ref.OpID).
		Scan(&status, &dev, &sha, &previewed)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		if ref.NeedPreview {
			return apperr.Conflict(CodePreviewRequired, "Preview the change first: nothing is applied that was not shown.")
		}
		_, err = tx.Exec(ctx, `INSERT INTO device_changes (id, organization_id, site_id, device_id, module, kind, status, spec, spec_sha,
				window_seconds, armed_at, next_check_at, created_by)
			SELECT $1, d.organization_id, d.site_id, d.id, $3, $4, 'armed', $5, $6, $7, now(), now() + make_interval(secs => $7::int + $8::int), $9
			FROM devices d WHERE d.id = $2`,
			ref.OpID, device, ref.Module, kind, spec, ref.SpecSha, window, int(settleAfter.Seconds()), creator)
	case err != nil:
		return err
	case status != StatusPreviewed || dev != device:
		return apperr.Conflict("op_used", "This operation ID was used already. Start again to get a new one.")
	case ref.NeedPreview && (sha != ref.SpecSha || previewed == nil || s.now().Sub(*previewed) > PreviewValid):
		return apperr.Conflict(CodePreviewRequired, "The preview is out of date or of another change. Preview it again.")
	default:
		_, err = tx.Exec(ctx, `UPDATE device_changes SET status = 'armed', kind = $2, spec = $3, spec_sha = $4, window_seconds = $5,
				armed_at = now(), next_check_at = now() + make_interval(secs => $5::int + $6::int), created_by = $7 WHERE id = $1`,
			ref.OpID, kind, spec, ref.SpecSha, window, int(settleAfter.Seconds()), creator)
	}
	if database.IsUniqueViolation(err) {
		// The race the pre-check cannot see: another change was armed on this computer at the same time.
		return apperr.Conflict(CodeRevertPending, "This computer has a change that is not yet kept. Keep it or revert it first.")
	}
	if err != nil {
		return err
	}
	return s.audit.Write(ctx, tx, audit.Event{
		Actor: c.Actor, Action: "device.change.open", Outcome: audit.Success, DeviceID: device,
		TargetType: "device_change", TargetID: ref.OpID.String(),
		Details: map[string]any{"module": ref.Module, "kind": kind, "windowSeconds": window, "specSha": ref.SpecSha},
	})
}

// Preview records that a preview of a specification ran on the computer, so
// that an apply of the same specification may follow within PreviewValid. A
// second preview of the same operation replaces the first.
func (s *Service) Preview(ctx context.Context, c access.Caller, device uuid.UUID, module string, opID uuid.UUID, specSha string, spec, preview json.RawMessage) error {
	m, ok := s.module(module)
	if !ok {
		return fmt.Errorf("changes: module %q is not registered", module)
	}
	d, err := devices.Lookup(ctx, s.db, c, device)
	if err != nil {
		return err
	}
	if err := c.Require(m.Perm, rbac.Site(d.OrganizationID, d.SiteID)); err != nil {
		return err
	}
	if specSha == "" || opID == uuid.Nil {
		return apperr.Invalid("opId", "A preview needs an operation ID and a specification hash.")
	}
	if len(spec) == 0 {
		spec = json.RawMessage(`{}`)
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `INSERT INTO device_changes (id, organization_id, site_id, device_id, module, kind, status, spec, spec_sha, preview, previewed_at, created_by)
			VALUES ($1, $2, $3, $4, $5, 'manual', 'previewed', $6, $7, $8, now(), $9)
			ON CONFLICT (id) DO UPDATE SET spec = $6, spec_sha = $7, preview = $8, previewed_at = now()
			WHERE device_changes.status = 'previewed' AND device_changes.device_id = $4`,
			opID, d.OrganizationID, d.SiteID, d.ID, module, spec, specSha, preview, actorID(c))
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return apperr.Conflict("op_used", "This operation ID was used already. Start again to get a new one.")
		}
		return nil
	})
}

func actorID(c access.Caller) *uuid.UUID {
	if c.IsSystem() || c.Actor.ID == uuid.Nil {
		return nil
	}
	return &c.Actor.ID
}

// Get reads one change of a computer the caller may see.
func (s *Service) Get(ctx context.Context, c access.Caller, device, opID uuid.UUID) (*Change, error) {
	if _, err := devices.Lookup(ctx, s.db, c, device); err != nil {
		return nil, err
	}
	var ch *Change
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		ch, err = scan(tx.QueryRow(ctx, `SELECT `+columns+` FROM device_changes c WHERE c.id = $1 AND c.device_id = $2`, opID, device))
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return ch, err
}

// List is a computer's open change (if any) and its last closed ones, newest
// first. Changes that were only previewed are left out.
func (s *Service) List(ctx context.Context, c access.Caller, device uuid.UUID) ([]Change, error) {
	if _, err := devices.Lookup(ctx, s.db, c, device); err != nil {
		return nil, err
	}
	out := []Change{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+columns+` FROM device_changes c WHERE c.device_id = $1 AND c.status <> 'previewed'
			ORDER BY (c.status IN ('armed', 'reverting')) DESC, c.created_at DESC LIMIT $2`, device, recentChanges+1)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			ch, err := scan(rows)
			if err != nil {
				return err
			}
			out = append(out, *ch)
		}
		return rows.Err()
	})
	return out, err
}

// PreviewOf is a computer's newest change that was only previewed for a module, or nil. The console's wizard shows
// it; List leaves it out.
func (s *Service) PreviewOf(ctx context.Context, c access.Caller, device uuid.UUID, module string) (*Change, error) {
	if _, err := devices.Lookup(ctx, s.db, c, device); err != nil {
		return nil, err
	}
	var out *Change
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		ch, err := scan(tx.QueryRow(ctx, `SELECT `+columns+` FROM device_changes c WHERE c.device_id = $1 AND c.module = $2 AND c.status = 'previewed'
			ORDER BY c.previewed_at DESC NULLS LAST LIMIT 1`, device, module))
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		out = ch
		return err
	})
	return out, err
}

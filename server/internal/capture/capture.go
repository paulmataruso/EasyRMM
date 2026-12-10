// Package capture is the console's packet capture (ADR-0107): a person starts
// a capture on a computer, the agent runs tcpdump (Linux) or pktmon (Windows)
// and uploads the file in resumable chunks, and the console opens it in a
// Wireshark-style viewer backed by sharkd in its own sealed container
// (viewer.go).
//
// A capture holds credentials and personal data. Starting, stopping, opening,
// downloading and deleting one are each audited, need the capture permissions
// at the computer's site and a step-up, and a capture is deleted when its
// retention ends.
package capture

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// KindPacketCapture is the job kind of the capture jobs (the job package owns
// the list of kinds; the constant lives here with the feature).
const KindPacketCapture = "packet_capture"

// Audit actions.
const (
	AuditStart    = "capture.start"
	AuditStop     = "capture.stop"
	AuditFinished = "capture.finished"
	AuditFailed   = "capture.failed"
	AuditView     = "capture.view"
	AuditDownload = "capture.download"
	AuditDelete   = "capture.delete"
	AuditExpire   = "capture.expire"
	AuditProbe    = "capture.interfaces"
)

// The states of a capture.
const (
	StateRunning   = "running"
	StateStopping  = "stopping"
	StateUploading = "uploading"
	StateReady     = "ready"
	StateFailed    = "failed"
)

// DefaultRetention is how long a finished capture is kept.
const DefaultRetention = 7 * 24 * time.Hour

// uploadSlack is how much past its size limit a capture file may grow: the
// tool stops a moment after it passes the limit.
const uploadSlack = 64 << 20

// Capture is one capture, as the console shows it.
type Capture struct {
	ID              uuid.UUID  `json:"id"`
	DeviceID        uuid.UUID  `json:"deviceId"`
	InterfaceID     string     `json:"interfaceId"`
	InterfaceName   string     `json:"interfaceName"`
	Filter          string     `json:"filter"`
	DurationSeconds int        `json:"durationSeconds"`
	MaxBytes        int64      `json:"maxBytes"`
	SnapLen         int        `json:"snapLen"`
	State           string     `json:"state"`
	Error           string     `json:"error,omitempty"`
	ReceivedBytes   int64      `json:"receivedBytes"`
	SizeBytes       *int64     `json:"sizeBytes"`
	SHA256          *string    `json:"sha256"`
	Packets         *int64     `json:"packets"`
	EndedBy         string     `json:"endedBy,omitempty"`
	CreatedBy       string     `json:"createdBy"`
	CreatedAt       time.Time  `json:"createdAt"`
	FinishedAt      *time.Time `json:"finishedAt"`
	ExpiresAt       time.Time  `json:"expiresAt"`
}

// StartInput is what a person asks for.
type StartInput struct {
	InterfaceID     string `json:"interfaceId"`
	Host            string `json:"host"`
	Port            int    `json:"port"`
	Protocol        string `json:"protocol"`
	BPF             string `json:"bpf"`
	DurationSeconds int    `json:"durationSeconds"`
	MaxBytes        int64  `json:"maxBytes"`
	// HeadersOnly keeps the first 96 bytes of each packet.
	HeadersOnly bool `json:"headersOnly"`
}

// Interfaces is what the agent last said a capture can use.
type Interfaces struct {
	Tool       string                        `json:"tool"`
	Present    bool                          `json:"present"`
	Interfaces []agentproto.CaptureInterface `json:"interfaces"`
	UpdatedAt  time.Time                     `json:"updatedAt"`
}

// Service runs captures.
type Service struct {
	db        *database.DB
	jobs      *jobs.Service
	audit     *audit.Logger
	dir       string
	retention time.Duration
	now       func() time.Time

	mu    sync.Mutex
	locks map[uuid.UUID]*sync.Mutex
	// Viewer, when set, is told when a capture is deleted.
	Viewer *Viewer
}

// New returns a Service that keeps capture files in dir and registers it to
// read the results of capture jobs.
func New(db *database.DB, js *jobs.Service, auditLog *audit.Logger, dir string, retention time.Duration) (*Service, error) {
	if retention <= 0 {
		retention = DefaultRetention
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("capture: making %s: %w", dir, err)
	}
	s := &Service{db: db, jobs: js, audit: auditLog, dir: dir, retention: retention, now: time.Now, locks: map[uuid.UUID]*sync.Mutex{}}
	js.RegisterNative(KindPacketCapture, s.record)
	return s, nil
}

// Dir is where capture files are kept.
func (s *Service) Dir() string { return s.dir }

func (s *Service) lock(id uuid.UUID) *sync.Mutex {
	s.mu.Lock()
	defer s.mu.Unlock()
	l := s.locks[id]
	if l == nil {
		l = &sync.Mutex{}
		s.locks[id] = l
	}
	return l
}

func (s *Service) path(id uuid.UUID) string     { return filepath.Join(s.dir, id.String()+".cap") }
func (s *Service) partPath(id uuid.UUID) string { return filepath.Join(s.dir, id.String()+".part") }

const columns = `c.id, c.device_id, c.interface_id, c.interface_name, c.filter_text, c.duration_seconds, c.max_bytes, c.snap_len, c.state, c.error,
	c.received_bytes, c.size_bytes, c.sha256, c.packets, c.ended_by, c.created_by_label, c.created_at, c.finished_at, c.expires_at`

func scan(row pgx.Row) (*Capture, error) {
	var c Capture
	err := row.Scan(&c.ID, &c.DeviceID, &c.InterfaceID, &c.InterfaceName, &c.Filter, &c.DurationSeconds, &c.MaxBytes, &c.SnapLen, &c.State, &c.Error,
		&c.ReceivedBytes, &c.SizeBytes, &c.SHA256, &c.Packets, &c.EndedBy, &c.CreatedBy, &c.CreatedAt, &c.FinishedAt, &c.ExpiresAt)
	return &c, err
}

// located is a capture with the computer's organization and site.
type located struct {
	*Capture
	org, site uuid.UUID
}

func (s *Service) find(ctx context.Context, scope database.Scope, id uuid.UUID) (*located, error) {
	var out *located
	err := s.db.ReadTx(ctx, scope, func(tx pgx.Tx) error {
		var org, site uuid.UUID
		var c Capture
		row := tx.QueryRow(ctx, `SELECT `+columns+`, d.organization_id, d.site_id FROM packet_captures c JOIN devices d ON d.id = c.device_id WHERE c.id = $1`, id)
		err := row.Scan(&c.ID, &c.DeviceID, &c.InterfaceID, &c.InterfaceName, &c.Filter, &c.DurationSeconds, &c.MaxBytes, &c.SnapLen, &c.State, &c.Error,
			&c.ReceivedBytes, &c.SizeBytes, &c.SHA256, &c.Packets, &c.EndedBy, &c.CreatedBy, &c.CreatedAt, &c.FinishedAt, &c.ExpiresAt, &org, &site)
		if err != nil {
			return err
		}
		out = &located{Capture: &c, org: org, site: site}
		return nil
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return out, err
}

// need finds a capture the caller holds perm for; a capture of a computer the
// caller cannot see is not found.
func (s *Service) need(ctx context.Context, c access.Caller, id uuid.UUID, perm rbac.Permission) (*located, error) {
	l, err := s.find(ctx, c.Scope, id)
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermDeviceView, rbac.Site(l.org, l.site)) {
		return nil, apperr.NotFound()
	}
	if !c.Can(perm, rbac.Site(l.org, l.site)) {
		return nil, apperr.Forbidden()
	}
	return l, nil
}

func (s *Service) event(c access.Caller, l *located, action string, details map[string]any) audit.Event {
	return audit.Event{Actor: c.Actor, Action: action, OrganizationID: l.org, SiteID: l.site, DeviceID: l.DeviceID,
		TargetType: "packet_capture", TargetID: l.ID.String(), Outcome: audit.Success, Details: details}
}

// agentEvent is an event of the computer's own agent.
func agentEvent(l *located, action string, details map[string]any) audit.Event {
	return audit.Event{Actor: audit.Actor{Type: audit.ActorAgent, ID: l.DeviceID, Label: "agent"}, Action: action, OrganizationID: l.org, SiteID: l.site,
		DeviceID: l.DeviceID, TargetType: "packet_capture", TargetID: l.ID.String(), Outcome: audit.Success, Details: details}
}

func jsonOf(v any) json.RawMessage { b, _ := json.Marshal(v); return b }

// device finds the computer and checks the permission and the platform.
func (s *Service) device(ctx context.Context, c access.Caller, id uuid.UUID, perm rbac.Permission) (*devices.Device, error) {
	d, err := devices.Lookup(ctx, s.db, c, id)
	if err != nil {
		return nil, err
	}
	if !c.Can(perm, rbac.Site(d.OrganizationID, d.SiteID)) {
		return nil, apperr.Forbidden()
	}
	if d.Platform != "linux" && d.Platform != "windows" {
		return nil, apperr.Invalid("deviceId", "Packet capture runs on Linux and Windows computers; this is not one.")
	}
	if d.Agent == nil {
		return nil, apperr.Invalid("deviceId", "This computer has no EasyRMM agent.")
	}
	return d, nil
}

// RefreshInterfaces asks the computer's agent for its interface list; the
// answer is read by Interfaces.
func (s *Service) RefreshInterfaces(ctx context.Context, c access.Caller, deviceID uuid.UUID) (*jobs.Job, error) {
	d, err := s.device(ctx, c, deviceID, rbac.PermCaptureRun)
	if err != nil {
		return nil, err
	}
	return s.jobs.CreateNativeJob(ctx, c, deviceID, jobs.NativeJob{
		Kind: KindPacketCapture, Name: "List the capture interfaces of " + d.Name, Shell: agentproto.ShellNative, Body: agentproto.NativeCaptureInterfaces,
		Args: []string{}, Params: json.RawMessage(`{}`), Timeout: 120, Payload: jsonOf(map[string]string{"action": "interfaces"}),
		Perm: rbac.PermCaptureRun, Verb: "capture packets", Requires: []string{agentproto.CapCapture}, Cannot: "capture packets", What: "packet capture",
		Platform: d.Platform, AuditAction: AuditProbe, Details: map[string]any{"device": d.Name}, WaitHours: 1,
	})
}

// Interfaces returns the interface list the agent last reported, or nil.
func (s *Service) Interfaces(ctx context.Context, c access.Caller, deviceID uuid.UUID) (*Interfaces, error) {
	if _, err := s.device(ctx, c, deviceID, rbac.PermCaptureRun); err != nil {
		return nil, err
	}
	var out *Interfaces
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var i Interfaces
		var raw []byte
		err := tx.QueryRow(ctx, `SELECT tool, present, interfaces, updated_at FROM packet_capture_interfaces WHERE device_id = $1`, deviceID).
			Scan(&i.Tool, &i.Present, &raw, &i.UpdatedAt)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		if err := json.Unmarshal(raw, &i.Interfaces); err != nil {
			return err
		}
		out = &i
		return nil
	})
	return out, err
}

// describe is the filter as text for the list.
func describe(in StartInput) string {
	if in.BPF != "" {
		return in.BPF
	}
	var parts []string
	if in.Host != "" {
		parts = append(parts, "host "+in.Host)
	}
	if in.Port != 0 {
		parts = append(parts, fmt.Sprintf("port %d", in.Port))
	}
	if in.Protocol != "" {
		parts = append(parts, in.Protocol)
	}
	return strings.Join(parts, " and ")
}

// Start starts a capture on a computer. Only one capture runs on a computer
// at a time.
func (s *Service) Start(ctx context.Context, c access.Caller, deviceID uuid.UUID, in StartInput) (*Capture, error) {
	d, err := s.device(ctx, c, deviceID, rbac.PermCaptureRun)
	if err != nil {
		return nil, err
	}
	if in.DurationSeconds == 0 {
		in.DurationSeconds = agentproto.CaptureDefaultSeconds
	}
	if in.MaxBytes == 0 {
		in.MaxBytes = agentproto.CaptureDefaultBytes
	}
	in.Host, in.BPF = strings.TrimSpace(in.Host), strings.TrimSpace(in.BPF)
	snap := 0
	if in.HeadersOnly {
		snap = agentproto.CaptureHeadersSnap
	}
	id := uuid.New()
	params := agentproto.CaptureRunParams{CaptureID: id.String(), Interface: in.InterfaceID, Host: in.Host, Port: in.Port, Protocol: in.Protocol, BPF: in.BPF,
		DurationSeconds: in.DurationSeconds, MaxBytes: in.MaxBytes, SnapLen: snap}
	if err := agentproto.CheckCapture(params, d.Platform); err != nil {
		return nil, apperr.Invalid("capture", capFirst(err.Error())+".")
	}
	name := in.InterfaceID
	if name == "" {
		name = "All network adapters"
	}
	if known, _ := s.Interfaces(ctx, c, deviceID); known != nil {
		for _, i := range known.Interfaces {
			if i.ID == in.InterfaceID {
				name = i.Name
			}
		}
	}
	var created *Capture
	// The caller's permission was checked above; the table's writes need the system scope.
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		now := s.now().UTC()
		_, err := tx.Exec(ctx, `INSERT INTO packet_captures (id, device_id, interface_id, interface_name, filter_text, duration_seconds, max_bytes, snap_len, state,
			created_by, created_by_label, created_at, expires_at) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 'running', $9, $10, $11, $12)`,
			id, deviceID, in.InterfaceID, truncate(name, 200), truncate(describe(in), 1100), in.DurationSeconds, in.MaxBytes, snap,
			nullUUID(c.Actor.ID), truncate(c.Actor.Label, 320), now, now.Add(time.Duration(in.DurationSeconds)*time.Second+s.retention+time.Hour))
		if err != nil {
			var pgErr interface{ SQLState() string }
			if errors.As(err, &pgErr) && pgErr.SQLState() == "23505" {
				return apperr.Conflict("capture_active", "A capture is already running on this computer. Stop it first.")
			}
			return err
		}
		c2, err := scan(tx.QueryRow(ctx, `SELECT `+columns+` FROM packet_captures c WHERE c.id = $1`, id))
		created = c2
		return err
	})
	if err != nil {
		return nil, err
	}
	pj, err := json.Marshal(params)
	if err != nil {
		return nil, err
	}
	job, err := s.jobs.CreateNativeJob(ctx, c, deviceID, jobs.NativeJob{
		Kind: KindPacketCapture, Name: "Packet capture on " + d.Name, Shell: agentproto.ShellNative, Body: agentproto.NativeCaptureRun,
		Args: []string{}, Params: pj, Timeout: in.DurationSeconds + agentproto.CaptureUploadGrace,
		Payload: jsonOf(map[string]string{"action": "run", "captureId": id.String()}),
		Perm:    rbac.PermCaptureRun, Verb: "capture packets", Requires: []string{agentproto.CapCapture}, Cannot: "capture packets", What: "packet capture",
		Platform: d.Platform, AuditAction: AuditStart,
		Details:   map[string]any{"captureId": id.String(), "interface": name, "filter": describe(in), "durationSeconds": in.DurationSeconds, "maxBytes": in.MaxBytes, "headersOnly": in.HeadersOnly},
		WaitHours: 1,
	})
	if err != nil {
		s.fail(ctx, id, "The capture could not be started: "+errText(err))
		return nil, err
	}
	_ = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE packet_captures SET job_id = $2 WHERE id = $1`, id, job.ID)
		return err
	})
	return created, nil
}

func errText(err error) string {
	if e, ok := apperr.As(err); ok {
		return e.Message
	}
	return "an error"
}

func capFirst(s string) string {
	if s == "" {
		return s
	}
	return strings.ToUpper(s[:1]) + s[1:]
}

func truncate(s string, n int) string {
	r := []rune(s)
	if len(r) > n {
		return string(r[:n])
	}
	return s
}

func nullUUID(id uuid.UUID) *uuid.UUID {
	if id == uuid.Nil {
		return nil
	}
	return &id
}

// List returns a computer's captures, newest first.
func (s *Service) List(ctx context.Context, c access.Caller, deviceID uuid.UUID) ([]*Capture, error) {
	d, err := devices.Lookup(ctx, s.db, c, deviceID)
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermCaptureView, rbac.Site(d.OrganizationID, d.SiteID)) {
		return nil, apperr.Forbidden()
	}
	out := []*Capture{}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+columns+` FROM packet_captures c WHERE c.device_id = $1 ORDER BY c.created_at DESC LIMIT 200`, deviceID)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			cp, err := scan(rows)
			if err != nil {
				return err
			}
			out = append(out, cp)
		}
		return rows.Err()
	})
	return out, err
}

// Get returns one capture.
func (s *Service) Get(ctx context.Context, c access.Caller, id uuid.UUID) (*Capture, error) {
	l, err := s.need(ctx, c, id, rbac.PermCaptureView)
	if err != nil {
		return nil, err
	}
	return l.Capture, nil
}

// Stop asks a running capture to end; the agent stops it and uploads what it
// has.
func (s *Service) Stop(ctx context.Context, c access.Caller, id uuid.UUID) (*Capture, error) {
	l, err := s.need(ctx, c, id, rbac.PermCaptureRun)
	if err != nil {
		return nil, err
	}
	if l.State != StateRunning {
		return nil, apperr.Conflict("capture_not_running", "This capture is not running.")
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE packet_captures SET state = 'stopping' WHERE id = $1 AND state = 'running'`, id)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return apperr.Conflict("capture_not_running", "This capture is not running.")
		}
		return s.audit.Write(ctx, tx, s.event(c, l, AuditStop, nil))
	})
	if err != nil {
		return nil, err
	}
	return s.Get(ctx, c, id)
}

// Delete removes a capture and its file; a running one is stopped first by
// the agent's next status call.
func (s *Service) Delete(ctx context.Context, c access.Caller, id uuid.UUID) error {
	l, err := s.need(ctx, c, id, rbac.PermCaptureRun)
	if err != nil {
		return err
	}
	return s.remove(ctx, l, func(tx pgx.Tx) error {
		return s.audit.Write(ctx, tx, s.event(c, l, AuditDelete, map[string]any{"state": l.State}))
	})
}

func (s *Service) remove(ctx context.Context, l *located, record func(pgx.Tx) error) error {
	m := s.lock(l.ID)
	m.Lock()
	defer m.Unlock()
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `DELETE FROM packet_captures WHERE id = $1`, l.ID); err != nil {
			return err
		}
		return record(tx)
	})
	if err != nil {
		return err
	}
	_ = os.Remove(s.path(l.ID))
	_ = os.Remove(s.partPath(l.ID))
	s.Viewer.Close(l.ID)
	s.mu.Lock()
	delete(s.locks, l.ID)
	s.mu.Unlock()
	return nil
}

// Opened is a capture the caller may read: its row and its file.
type Opened struct {
	*Capture
	Path string
}

// Open returns a ready capture and the path of its file, and audits the read.
// why is "view" or "download".
func (s *Service) Open(ctx context.Context, c access.Caller, id uuid.UUID, why string) (*Opened, error) {
	l, err := s.need(ctx, c, id, rbac.PermCaptureView)
	if err != nil {
		return nil, err
	}
	if l.State != StateReady {
		return nil, apperr.Conflict("capture_not_ready", "This capture is not finished.")
	}
	if _, err := os.Stat(s.path(id)); err != nil {
		return nil, apperr.Conflict("capture_gone", "The capture's file is no longer on the server.")
	}
	action := AuditView
	if why == "download" {
		action = AuditDownload
	}
	if err := s.audit.Record(ctx, s.event(c, l, action, nil)); err != nil {
		return nil, err
	}
	return &Opened{Capture: l.Capture, Path: s.path(id)}, nil
}

// Authorize checks that the caller may read a ready capture, without auditing,
// for the viewer's calls after Open.
func (s *Service) Authorize(ctx context.Context, c access.Caller, id uuid.UUID) (*Opened, error) {
	l, err := s.need(ctx, c, id, rbac.PermCaptureView)
	if err != nil {
		return nil, err
	}
	if l.State != StateReady {
		return nil, apperr.Conflict("capture_not_ready", "This capture is not finished.")
	}
	return &Opened{Capture: l.Capture, Path: s.path(id)}, nil
}

// fail ends a capture as failed, unless it already ended.
func (s *Service) fail(ctx context.Context, id uuid.UUID, msg string) {
	_ = s.finish(ctx, id, msg)
}

func (s *Service) finish(ctx context.Context, id uuid.UUID, msg string) error {
	l, err := s.find(ctx, database.System, id)
	if err != nil {
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE packet_captures SET state = 'failed', error = $2, finished_at = $3, expires_at = $4
			WHERE id = $1 AND state IN ('running', 'stopping', 'uploading')`, id, truncate(msg, 2000), s.now().UTC(), s.now().UTC().Add(24*time.Hour))
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return nil
		}
		_ = os.Remove(s.partPath(id))
		ev := agentEvent(l, AuditFailed, map[string]any{"error": truncate(msg, 500)})
		ev.Outcome = audit.Failure
		return s.audit.Write(ctx, tx, ev)
	})
}

// record reads the result of a capture job in its transaction.
func (s *Service) record(ctx context.Context, tx pgx.Tx, r jobs.NativeResult) error {
	var p struct {
		Action    string `json:"action"`
		CaptureID string `json:"captureId"`
	}
	if err := json.Unmarshal(r.Payload, &p); err != nil {
		return nil //nolint:nilerr // a job this package did not make has nothing to read
	}
	env, err := parseResult(r.Stdout)
	if err != nil {
		return jobs.RefusedResult("the agent's answer was not understood")
	}
	switch p.Action {
	case "interfaces":
		if !env.OK {
			return jobs.RefusedResult("the agent could not list the interfaces: " + env.Message)
		}
		var res agentproto.CaptureInterfacesResult
		if err := json.Unmarshal(env.Data, &res); err != nil {
			return jobs.RefusedResult("the interface list was not understood")
		}
		if res.Tool != "tcpdump" && res.Tool != "pktmon" {
			return jobs.RefusedResult("the interface list names no known tool")
		}
		if res.Interfaces == nil {
			res.Interfaces = []agentproto.CaptureInterface{}
		}
		_, err := tx.Exec(ctx, `INSERT INTO packet_capture_interfaces (device_id, tool, present, interfaces, updated_at) VALUES ($1, $2, $3, $4, $5)
			ON CONFLICT (device_id) DO UPDATE SET tool = $2, present = $3, interfaces = $4, updated_at = $5`,
			r.Device, res.Tool, res.Present, jsonOf(res.Interfaces), s.now().UTC())
		return err
	case "run":
		id, err := uuid.Parse(p.CaptureID)
		if err != nil || env.OK {
			return nil //nolint:nilerr // a job without a capture's id has nothing to fail; the agent's own done call finishes a capture that worked
		}
		// A capture that failed in the agent: the agent also said so with its done call, which wins.
		_, err = tx.Exec(ctx, `UPDATE packet_captures SET state = 'failed', error = $2, finished_at = $3, expires_at = $4
			WHERE id = $1 AND device_id = $5 AND state IN ('running', 'stopping', 'uploading')`,
			id, truncate(capFirst(env.Message), 2000), s.now().UTC(), s.now().UTC().Add(24*time.Hour), r.Device)
		return err
	}
	return nil
}

type resultEnvelope struct {
	OK      bool
	Data    json.RawMessage
	Message string
}

// parseResult reads the last result line of a native job's output.
func parseResult(stdout string) (resultEnvelope, error) {
	lines := strings.Split(strings.TrimSpace(stdout), "\n")
	last := strings.TrimSpace(lines[len(lines)-1])
	body, ok := strings.CutPrefix(last, agentproto.NativeResultPrefix)
	if !ok {
		return resultEnvelope{}, errors.New("no result line")
	}
	var env struct {
		OK    bool            `json:"ok"`
		Data  json.RawMessage `json:"data"`
		Error struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.Unmarshal([]byte(body), &env); err != nil {
		return resultEnvelope{}, err
	}
	return resultEnvelope{OK: env.OK, Data: env.Data, Message: env.Error.Message}, nil
}

// Sweep deletes captures past their retention and fails the ones whose job
// never finished.
func (s *Service) Sweep(ctx context.Context) error {
	type item struct {
		l       *located
		expired bool
	}
	var items []item
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT c.id, (c.expires_at < $1) FROM packet_captures c
			WHERE c.expires_at < $1 OR (c.state IN ('running', 'stopping', 'uploading') AND c.created_at + make_interval(secs => c.duration_seconds + $2) < $1)`,
			s.now().UTC(), 3600+agentproto.CaptureUploadGrace)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			var exp bool
			if err := rows.Scan(&id, &exp); err != nil {
				return err
			}
			items = append(items, item{l: &located{Capture: &Capture{ID: id}}, expired: exp})
		}
		return rows.Err()
	})
	if err != nil {
		return err
	}
	for _, it := range items {
		l, err := s.find(ctx, database.System, it.l.ID)
		if err != nil {
			continue
		}
		if it.expired && l.State != StateRunning && l.State != StateStopping && l.State != StateUploading {
			if err := s.remove(ctx, l, func(tx pgx.Tx) error {
				return s.audit.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("capture"), Action: AuditExpire, OrganizationID: l.org, SiteID: l.site,
					DeviceID: l.DeviceID, TargetType: "packet_capture", TargetID: l.ID.String(), Outcome: audit.Success})
			}); err != nil {
				return err
			}
			continue
		}
		if l.State == StateRunning || l.State == StateStopping || l.State == StateUploading {
			_ = s.finish(ctx, l.ID, "The capture did not finish: the computer did not run or complete the job in time.")
		}
	}
	// Part files with no row.
	s.sweepOrphans(ctx)
	return nil
}

func (s *Service) sweepOrphans(ctx context.Context) {
	entries, err := os.ReadDir(s.dir)
	if err != nil {
		return
	}
	for _, e := range entries {
		name := e.Name()
		id, err := uuid.Parse(strings.TrimSuffix(strings.TrimSuffix(name, ".cap"), ".part"))
		if err != nil {
			continue
		}
		if _, err := s.find(ctx, database.System, id); errors.Is(err, apperr.ErrNotFound) {
			info, ierr := e.Info()
			if ierr == nil && time.Since(info.ModTime()) > time.Hour {
				_ = os.Remove(filepath.Join(s.dir, name))
			}
		}
	}
}

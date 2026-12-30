package hyperv

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/guardian"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/trust"
)

// ResultEvent is a Hyper-V module action's result, recorded in the transaction that stores it (the wiring adapts
// jobs.WinmodResultEvent).
type ResultEvent struct {
	Action   winmod.Action
	RunID    uuid.UUID
	DeviceID uuid.UUID
	OrgID    uuid.UUID
	SiteID   uuid.UUID
	Result   *winmod.Result
	Params   []byte
}

// StatusAction is the action whose result settles records.
const StatusAction = "hyperv.op_status"

// notStartedCodes are the refusals a starting script gives before it writes its journal entry (contract section 7.1):
// nothing started, so the record is not_started. import_disk_outside is not on the list: it can come from the runner's
// own step, and only the journal can say.
var notStartedCodes = []string{"runner_unavailable", "insufficient_space", "switch_missing", "vm_busy", "vhd_busy", "exists",
	"path_refused", "staging_path", "vm_must_be_off", "vm_state", "not_found", "clustered_vm", "access_denied", "not_supported",
	"module_missing", "hyperv_not_running", "os_unsupported", "jobs_running", "restart_pending", "clustered_host",
	// The pre-checks of the wave 1 packages (HV_W1_BRIEFS), named as the contract names them (vhd_busy, not vhd_in_use).
	"iso_missing", "parent_missing", "insufficient_memory", "not_dynamic", "not_larger", "below_minimum", "vhd_is_parent",
	"checkpoint_busy", "checkpoints_disabled", "same_folder",
	// Refusals the wave 1 operation scripts give before their journal write: the common ones the lib adds (shielded_vm, vm_renamed),
	// storage's, and checkpoints'. Settings, network and host actions start no operation, so their codes never reach this list.
	"shielded_vm", "vm_renamed", "file_type", "vhd_in_use", "checkpoint_chain", "vhd_differencing", "not_differencing",
	"not_smaller", "no_free_slot", "boot_disk", "size_changed", "checkpoint_renamed", "replica_checkpoint",
	// The per-VM grant's (W3-6a): its script checks all of these before its journal write.
	"guardian_unavailable", "tpm_off", "protector_unreadable", "tpm_owner_missing", "guardian_mismatch", "already_granted",
	// Export to a share and import with copy (ADR-0115 section 5): what their starting scripts refuse before the journal write.
	"share_path_refused", "share_unreachable", "share_unencrypted", "import_no_manifest", "share_manifest_invalid", "import_size_mismatch",
	// A move between hosts (W3-3a): what the receive and the send refuse before their journal write.
	"vm_here", "csv_path_refused", "replication_enabled", "migration_disabled", "migration_auth", "migration_unreachable",
	"migration_smb_blocked", "migration_incompatible", "peer_not_trusted", "unencrypted_migration_refused",
	// A move of a clustered role and its storage (W3-8b): what the two nodes refuse before their journal write.
	"cluster_unavailable", "role_not_here", "node_not_up", "cau_running", "cau_unknown", "node_draining", "role_stopped", "protected_network",
	// The guardian copy's receive (W3-6b): the keys are here already, or another copy of the guardian is open.
	"guardian_here", "guardian_copy_open",
	// Missing folders (export, import with copy), and the replica host's refusals.
	"folder_missing", "replica_not_ours", "replica_vms_receiving", "replica_firewall_missing", "replica_port_differs",
	// What the remaining starting scripts refuse before the journal write: the request's own fields, a moved drive,
	// replication's state checks, an image download's address checks and an install on a stopped VM.
	"invalid_params", "disk_changed", "replica_critical", "replica_state", "replica_reverse_not_ready", "replica_same_host",
	"replica_peer_mismatch", "recovery_point_missing", "no_integration", "vm_not_running",
	"iso_busy", "iso_size_unknown", "iso_too_large", "url_refused", "url_unreachable"}

// journalOnlyCodes are refusals that leave the record to the host's journal whatever else the result says: the
// operation was started by an earlier delivery, or the refusal can come from the runner's own step.
var journalOnlyCodes = []string{"already_started", "import_disk_outside"}

// nothingStarted says a refusal of a starting script means that nothing started: the script says so itself
// (notStarted), or, for a result without that, the code is one it only gives before its journal write. A list kept by
// hand misses codes, so the script's word comes first.
func nothingStarted(e *winmod.ResultError) bool {
	if e == nil || slices.Contains(journalOnlyCodes, e.Code) {
		return false
	}
	return e.NotStarted || slices.Contains(notStartedCodes, e.Code)
}

// OnResult is the hook a recorded result of a Hyper-V action goes through: op_status settles records, an operation's
// start result or refusal moves its record, and a control action's result applies its effect. It runs in the
// recording transaction, so a result and its settlement are one write.
func (s *Service) OnResult(ctx context.Context, tx pgx.Tx, ev ResultEvent) error {
	a := ev.Action
	switch {
	case a.Name == StatusAction:
		if ev.Result != nil && ev.Result.OK {
			return s.applyStatus(ctx, tx, ev)
		}
		return nil
	case a.Name == trust.ActionStatus:
		if ev.Result != nil && ev.Result.OK {
			return s.auditExpiredTrusts(ctx, tx, ev)
		}
		return nil
	case a.Name == guardian.SendAction:
		return s.onGuardianSent(ctx, tx, ev)
	case a.Operation != "":
		return s.applyStart(ctx, tx, ev)
	case a.Control == guardian.ControlImport:
		if err := s.applyControl(ctx, tx, ev); err != nil {
			return err
		}
		return s.onGuardianImported(ctx, tx, ev)
	case a.Control != "":
		return s.applyControl(ctx, tx, ev)
	}
	return nil
}

// loadForUpdate reads a record and locks it.
func loadForUpdate(ctx context.Context, tx pgx.Tx, id uuid.UUID) (*Record, error) {
	r, err := scanRecord(tx.QueryRow(ctx, `SELECT `+recordColumns+recordFrom+` WHERE o.id = $1 FOR UPDATE OF o`, id))
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	return r, err
}

func opIDOf(params []byte) (uuid.UUID, bool) {
	var p struct {
		OpID string `json:"opId"`
	}
	if json.Unmarshal(params, &p) != nil {
		return uuid.Nil, false
	}
	id, err := uuid.Parse(p.OpID)
	return id, err == nil
}

// applyStart handles the result of an operation's starting script.
func (s *Service) applyStart(ctx context.Context, tx pgx.Tx, ev ResultEvent) error {
	id, ok := opIDOf(ev.Params)
	if !ok {
		return nil
	}
	r, err := loadForUpdate(ctx, tx, id)
	if err != nil || r == nil || (r.State != StateRecorded && r.State != StateSent) {
		return err
	}
	if ev.Result.OK {
		var st startResult
		if json.Unmarshal(ev.Result.Data, &st) != nil {
			return nil //nolint:nilerr // a result that is no start result has nothing to adopt
		}
		ids := r.WinmodJobIDs
		if st.JobID != nil && *st.JobID != "" && !slices.Contains(ids, *st.JobID) {
			ids = append(ids, *st.JobID)
		}
		_, err := tx.Exec(ctx, `UPDATE hyperv_operations SET state = 'running', winmod_job_ids = $2, epoch = greatest(epoch, $3), last_progress_at = now(), reread = true WHERE id = $1`,
			id, ids, max(st.Epoch, 1))
		return err
	}
	code := ev.Result.Error.Code
	switch {
	case code == "already_started":
		// Delivered and started: the journal settles it.
		_, err := tx.Exec(ctx, `UPDATE hyperv_operations SET state = 'sent', reread = true WHERE id = $1 AND state = 'recorded'`, id)
		return err
	case nothingStarted(ev.Result.Error):
		return s.settle(ctx, tx, r, StateNotStarted, "system", map[string]any{"refusal": code, "message": ev.Result.Error.Message})
	}
	// Any other refusal, or one the script gave after its journal write: only the journal can say.
	_, err = tx.Exec(ctx, `UPDATE hyperv_operations SET state = 'sent', reread = true WHERE id = $1 AND state = 'recorded'`, id)
	return err
}

// applyControl handles the result of op_resume, op_rollback, op_close, hold_release, job_cancel and op_pair_end (whose effect the read that
// follows settles from the journal).
func (s *Service) applyControl(ctx context.Context, tx pgx.Tx, ev ResultEvent) error {
	id, ok := opIDOf(ev.Params)
	if !ok {
		return nil
	}
	r, err := loadForUpdate(ctx, tx, id)
	if err != nil || r == nil {
		return err
	}
	if !ev.Result.OK {
		// A host that says the entry is not what the server thinks (changed, not interrupted, not closable, nothing to
		// undo) is read again at once: its journal, not this refusal, says what the record is now.
		switch ev.Result.Error.Code {
		case "stale_request", "not_closable", "not_interrupted", "no_rollback", "not_waiting", "vm_arrived", codeCopyNotWaiting:
			_, err = tx.Exec(ctx, `UPDATE hyperv_operations SET reread = true WHERE id = $1`, id)
		}
		return err
	}
	var cr controlResult
	_ = json.Unmarshal(ev.Result.Data, &cr)
	switch ev.Action.Control {
	case winmod.ControlResume, winmod.ControlRollback:
		if r.State != StateInterrupted {
			return nil
		}
		// The host took it: the operation runs again, and holds again (a person's release stays released).
		_, err = tx.Exec(ctx, `UPDATE hyperv_operations SET state = 'running', epoch = greatest(epoch, $2), reread = true, last_progress_at = now(),
				hold = CASE WHEN hold_released_by IS NULL AND now() - hold_started_at < make_interval(secs => hold_ceiling_seconds) THEN true ELSE hold END,
				hold_expiring_at = NULL
			WHERE id = $1`, id, max(cr.Epoch, r.Epoch))
		if err != nil {
			return err
		}
		return s.resolveAlerts(ctx, tx, r, AlertInterrupted, AlertExpiring)
	case winmod.ControlClose:
		if !r.Open {
			// The housekeeping close of a record a person closed while its host was away: the entry is marked now.
			_, err = tx.Exec(ctx, `UPDATE hyperv_operations SET close_pending = false WHERE id = $1`, id)
			return err
		}
		if isTerminalEntry(cr.State) && cr.State != StateAbandoned {
			// The host's entry had already ended by itself (a failed import, for one): it is not closed here, the
			// journal's own end state settles the record at the read that follows.
			_, err = tx.Exec(ctx, `UPDATE hyperv_operations SET reread = true WHERE id = $1`, id)
			return err
		}
		return s.settle(ctx, tx, r, StateAbandoned, "close", map[string]any{"epoch": cr.Epoch})
	default:
		_, err = tx.Exec(ctx, `UPDATE hyperv_operations SET reread = true WHERE id = $1`, id)
		return err
	}
}

// settledSafe is the safe state a record keeps once it has ended. The host writes the safe state before a step runs and
// does not write it again when the entry ends, so: an operation that did what it was asked (or was rolled back) keeps
// none, and one that ended while it waited for the other host no longer says that it waits or holds restarts.
func settledSafe(kind, state string, safe json.RawMessage, why string) any {
	if state == StateSucceeded || state == StateRolledBack {
		return nil
	}
	var ss struct {
		Code string `json:"code"`
	}
	if json.Unmarshal(safe, &ss) == nil && strings.HasSuffix(ss.Code, ".await") {
		if why == "" {
			why = "This host no longer waits for the other one, and holds no restarts."
		}
		return []byte(raw(map[string]string{"code": kind + ".released", "text": why}))
	}
	return nullRaw(safe)
}

// errorText is the message of an entry's or a record's error, or "".
func errorText(raw json.RawMessage) string {
	var e struct {
		Message string `json:"message"`
	}
	_ = json.Unmarshal(raw, &e)
	return e.Message
}

// settle ends a record: it holds nothing, its alerts close, and the change is audited on every device of the record.
// A record that was closed while its host's journal may still be read is read once more, so that it shows its steps as
// they ended.
func (s *Service) settle(ctx context.Context, tx pgx.Tx, r *Record, state, by string, detail map[string]any) error {
	d := raw(detail)
	if _, err := tx.Exec(ctx, `UPDATE hyperv_operations SET state = $2, settled_at = now(), hold = false, close_pending = false, reread = $4,
			safe_state = $5::jsonb, detail = detail || $3::jsonb, last_observed_at = coalesce(last_observed_at, now())
		WHERE id = $1`, r.ID, state, d, state == StateAbandoned, settledSafe(r.Kind, state, r.SafeState, "")); err != nil {
		return err
	}
	if err := s.resolveAlerts(ctx, tx, r, AlertInterrupted, AlertExpiring, AlertLong); err != nil {
		return err
	}
	return s.auditOp(ctx, tx, audit.SystemActor("hyperv"), "hyperv.operation_"+state, r, map[string]any{"by": by, "was": r.State})
}

// ---- op_status ----

func (s *Service) applyStatus(ctx context.Context, tx pgx.Tx, ev ResultEvent) error {
	var st Status
	if err := json.Unmarshal(ev.Result.Data, &st); err != nil {
		return nil //nolint:nilerr // a result of a shape the server does not know settles nothing
	}
	now := s.now()
	if _, err := tx.Exec(ctx, `INSERT INTO hyperv_host_reads (device_id, read_at, boot_time, runner) VALUES ($1, $2, $3, $4)
		ON CONFLICT (device_id) DO UPDATE SET read_at = excluded.read_at, boot_time = excluded.boot_time, runner = excluded.runner`,
		ev.DeviceID, now, st.BootTime, nullRaw(st.Runner)); err != nil {
		return err
	}
	var statusRunAt time.Time
	if err := tx.QueryRow(ctx, `SELECT created_at FROM job_runs WHERE id = $1`, ev.RunID).Scan(&statusRunAt); err != nil {
		return err
	}
	seen := map[uuid.UUID]bool{}
	for _, e := range st.Entries {
		id, err := uuid.Parse(e.OpID)
		if err != nil {
			continue
		}
		seen[id] = true
		if err := s.applyEntry(ctx, tx, ev, st, e, id); err != nil {
			return err
		}
	}
	for _, t := range st.Tombstones {
		id, err := uuid.Parse(t.OpID)
		if err != nil {
			continue
		}
		seen[id] = true
		if err := s.applyTombstone(ctx, tx, t, id); err != nil {
			return err
		}
	}
	// An ended record that was to be read once more, and that a whole answer does not list, is not asked for again.
	if st.Truncated.Entries == 0 {
		ids := make([]uuid.UUID, 0, len(seen))
		for id := range seen {
			ids = append(ids, id)
		}
		if _, err := tx.Exec(ctx, `UPDATE hyperv_operations SET reread = false WHERE device_id = $1 AND reread AND settled_at IS NOT NULL AND NOT (id = ANY ($2))`,
			ev.DeviceID, ids); err != nil {
			return err
		}
	}
	// What the server holds open for this host and the host does not list.
	rows, err := tx.Query(ctx, `SELECT `+recordColumns+recordFrom+` WHERE o.device_id = $1 AND o.settled_at IS NULL ORDER BY o.created_at FOR UPDATE OF o`, ev.DeviceID)
	if err != nil {
		return err
	}
	var open []*Record
	for rows.Next() {
		r, err := scanRecord(rows)
		if err != nil {
			rows.Close()
			return err
		}
		open = append(open, r)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	for _, r := range open {
		if seen[r.ID] {
			continue
		}
		if err := s.absent(ctx, tx, r, st, statusRunAt); err != nil {
			return err
		}
	}
	return nil
}

func nullRaw(r json.RawMessage) any {
	if len(r) == 0 || string(r) == "null" {
		return nil
	}
	return []byte(r)
}

// wholeFor says that this answer can show that the host has nothing under a record's ID: either nothing was cut from it,
// or the record was asked for by ID and the host lists the ID as missing (no entry and no tombstone under that name).
func wholeFor(st Status, id uuid.UUID) bool {
	if st.Truncated.Entries == 0 && st.Truncated.Tombstones == 0 {
		return true
	}
	return slices.ContainsFunc(st.Missing, func(m string) bool { return strings.EqualFold(m, id.String()) })
}

// absent handles an open record the host did not list. A run that was delivered and left no entry is unknown, never
// not_started. An answer that is not whole for the record (wholeFor) decides nothing: the record is marked, and the next
// read asks for it by ID. A recorded record, and a sent one whose run has not ended, wait as they are.
func (s *Service) absent(ctx context.Context, tx pgx.Tx, r *Record, st Status, statusRunAt time.Time) error {
	switch r.State {
	case StateRecorded:
		return nil
	case StateUnknown:
		if !wholeFor(st, r.ID) {
			return askByID(ctx, tx, r)
		}
		done, err := s.settleRefused(ctx, tx, r, st, statusRunAt)
		if err != nil || done {
			return err
		}
		// Answered, and it stays unknown: the mark goes, or the host would be read at every pass for good.
		_, err = tx.Exec(ctx, `UPDATE hyperv_operations SET reread = false WHERE id = $1 AND reread`, r.ID)
		return err
	case StateSent:
		if r.RunID == nil {
			return nil
		}
		var status string
		var sent, finished *time.Time
		if err := tx.QueryRow(ctx, `SELECT status, sent_at, finished_at FROM job_runs WHERE id = $1`, *r.RunID).Scan(&status, &sent, &finished); err != nil {
			return err
		}
		switch {
		case sent == nil && (status == "expired" || status == "canceled"):
			return s.settle(ctx, tx, r, StateNotStarted, "system", map[string]any{"run": status})
		case sent != nil && finished != nil && statusRunAt.After(*finished):
			if !wholeFor(st, r.ID) {
				// The entry of the ended run may be what was cut.
				return askByID(ctx, tx, r)
			}
			if done, err := s.settleRefused(ctx, tx, r, st, statusRunAt); err != nil || done {
				return err
			}
			// The run ended, and a read made after it shows no entry and no tombstone.
			return s.toUnknown(ctx, tx, r, "The run ended and the host has no journal entry for it.")
		}
		return nil
	}
	if !wholeFor(st, r.ID) {
		return askByID(ctx, tx, r)
	}
	return s.toUnknown(ctx, tx, r, "The host no longer lists this operation. Its journal may have been lost or the host restored from a backup.")
}

// askByID marks a record so that the watcher's next read of its host names it (readHosts).
func askByID(ctx context.Context, tx pgx.Tx, r *Record) error {
	_, err := tx.Exec(ctx, `UPDATE hyperv_operations SET reread = true WHERE id = $1`, r.ID)
	return err
}

// settleRefused settles not_started an open record, not listed by the host, whose starting run ended with a refusal
// that says nothing started, when the read was made after that run and is whole for the record (wholeFor: a cut answer may
// have left the entry out, unless the host names the ID as missing). It frees a record that an earlier release left open for good.
func (s *Service) settleRefused(ctx context.Context, tx pgx.Tx, r *Record, st Status, statusRunAt time.Time) (bool, error) {
	if r.RunID == nil || !wholeFor(st, r.ID) {
		return false, nil
	}
	var stored []byte
	err := tx.QueryRow(ctx, `SELECT w.error FROM job_runs r JOIN winmod_run_results w ON w.run_id = r.id
		WHERE r.id = $1 AND NOT w.ok AND r.finished_at < $2`, *r.RunID, statusRunAt).Scan(&stored)
	if errors.Is(err, pgx.ErrNoRows) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	var e winmod.ResultError
	if json.Unmarshal(stored, &e) != nil || !nothingStarted(&e) {
		return false, nil //nolint:nilerr // a stored refusal that cannot be read says nothing: the record waits as before
	}
	return true, s.settle(ctx, tx, r, StateNotStarted, "system", map[string]any{"refusal": e.Code, "message": e.Message})
}

// toUnknown makes an open record unknown: it stays held, and its alert opens.
func (s *Service) toUnknown(ctx context.Context, tx pgx.Tx, r *Record, why string) error {
	if _, err := tx.Exec(ctx, `UPDATE hyperv_operations SET state = 'unknown', reread = false, detail = detail || $2::jsonb,
			hold = CASE WHEN hold_released_by IS NULL AND now() - hold_started_at < make_interval(secs => hold_ceiling_seconds) THEN true ELSE hold END,
			hold_stalled_seconds = hold_ceiling_seconds
		WHERE id = $1`, r.ID, raw(map[string]any{"unknownBecause": why})); err != nil {
		return err
	}
	r.State = StateUnknown
	if err := s.auditOp(ctx, tx, audit.SystemActor("hyperv"), "hyperv.operation_unknown", r, map[string]any{"why": why}); err != nil {
		return err
	}
	return s.raiseInterrupted(ctx, tx, r, why)
}

// mapped is the record state an entry's state gives.
func mapped(r *Record, entry string) string {
	switch entry {
	case "starting", "running":
		if r != nil && r.Adopted {
			return StateAdopted
		}
		return StateRunning
	case "interrupted":
		if r != nil && r.Adopted {
			return StateAdopted
		}
		return StateInterrupted
	case "succeeded", "failed", "canceled", "rolled_back", "abandoned":
		return entry
	}
	return ""
}

// progressHash is a short hash of what moves in an entry, so that the server can see progress on its own clock without
// reading a time from the host.
func progressHash(e Entry) string {
	h := sha256.New()
	h.Write([]byte(e.State + "|" + e.Direction + "|"))
	h.Write([]byte(strings.Join([]string{itoa(e.Percent), itoa(e.Epoch)}, "|")))
	var steps []entryStep
	if json.Unmarshal(e.Steps, &steps) == nil {
		for _, st := range steps {
			h.Write([]byte("|" + st.Name + ":" + st.State + ":" + itoa(st.Percent) + ":" + string(st.Progress)))
		}
	}
	return hex.EncodeToString(h.Sum(nil))[:24]
}

func itoa(n int) string { b, _ := json.Marshal(n); return string(b) }

func jobIDsOf(e Entry) []string {
	var steps []entryStep
	out := []string{}
	if json.Unmarshal(e.Steps, &steps) != nil {
		return out
	}
	for _, st := range steps {
		if st.JobID != nil && *st.JobID != "" && !slices.Contains(out, *st.JobID) {
			out = append(out, *st.JobID)
		}
	}
	return out
}

func (s *Service) applyEntry(ctx context.Context, tx pgx.Tx, ev ResultEvent, st Status, e Entry, id uuid.UUID) error {
	r, err := loadForUpdate(ctx, tx, id)
	if err != nil {
		return err
	}
	if r == nil {
		return s.adopt(ctx, tx, ev, st, e, id)
	}
	full := len(e.Steps) > 0 && e.Steps[0] == '['
	if !r.Open && full && isTerminalEntry(e.State) && r.DeviceID == ev.DeviceID {
		if err := refreshEnded(ctx, tx, r, e); err != nil {
			return err
		}
	}
	if r.State == StateAbandoned && r.ClosePending {
		// Closed on the server while the host was away: keep the entry's epoch, for the housekeeping close, and stop
		// once the entry has ended.
		_, err := tx.Exec(ctx, `UPDATE hyperv_operations SET epoch = $2, close_pending = $3, last_observed_at = now() WHERE id = $1`,
			id, max(e.Epoch, r.Epoch), !isTerminalEntry(e.State))
		return err
	}
	if r.State == StateAbandoned || (!r.Open && r.State != StateNotStarted) {
		return nil
	}
	if r.DeviceID != ev.DeviceID && !slices.Contains(r.PeerDeviceIDs, ev.DeviceID) {
		return nil // another computer's record: this host may not settle it
	}
	next := mapped(r, e.State)
	if next == "" {
		return nil
	}
	hash := r.ProgressHash
	progressed := false
	if full {
		if h := progressHash(e); h != r.ProgressHash {
			hash, progressed = h, true
		}
	} else if e.State != r.State {
		progressed = true
	}
	terminal := isTerminalEntry(e.State)
	steps, outputs, safe := nullRaw(e.Steps), nullRaw(e.Outputs), nullRaw(e.SafeState)
	ids := r.WinmodJobIDs
	for _, j := range jobIDsOf(e) {
		if !slices.Contains(ids, j) {
			ids = append(ids, j)
		}
	}
	var settled any
	if terminal {
		settled = s.now()
	}
	detail := map[string]any{}
	if len(e.Error) > 0 && string(e.Error) != "null" {
		detail["error"] = e.Error
	}
	if terminal {
		last := e.SafeState
		if len(last) == 0 {
			last = r.SafeState
		}
		safe = settledSafe(r.Kind, next, last, errorText(e.Error))
	}
	if e.Direction != "" {
		detail["direction"] = e.Direction
	}
	if _, err := tx.Exec(ctx, `UPDATE hyperv_operations SET state = $2, epoch = $3, steps = coalesce($4::jsonb, steps), outputs = coalesce($5::jsonb, outputs),
			safe_state = CASE WHEN $11::timestamptz IS NULL THEN coalesce($6::jsonb, safe_state) ELSE $6::jsonb END,
			percent = $7, winmod_job_ids = $8, progress_hash = $9,
			last_progress_at = CASE WHEN $10 THEN now() ELSE last_progress_at END, last_observed_at = now(),
			-- an ended entry that came as a summary has no steps: the next read asks for it by ID
			reread = $13,
			settled_at = $11, detail = detail || $12::jsonb,
			hold_stalled_seconds = CASE WHEN $2 IN ('interrupted', 'adopted', 'unknown') THEN hold_ceiling_seconds ELSE hold_stalled_seconds END,
			hold = CASE WHEN $11::timestamptz IS NOT NULL THEN false
				WHEN hold_released_by IS NULL AND now() - hold_started_at < make_interval(secs => hold_ceiling_seconds)
					AND ($10 OR $2 IN ('interrupted', 'adopted', 'unknown')) THEN true ELSE hold END,
			hold_expiring_at = CASE WHEN $10 THEN NULL ELSE hold_expiring_at END
		WHERE id = $1`, id, next, max(e.Epoch, r.Epoch), steps, outputs, safe, min(max(e.Percent, 0), 100), ids, hash, progressed, settled, raw(detail), terminal && !full); err != nil {
		return err
	}
	if progressed {
		if err := s.resolveAlerts(ctx, tx, r, AlertExpiring); err != nil {
			return err
		}
	}
	prev := r.State
	r.State, r.Epoch = next, max(e.Epoch, r.Epoch)
	if len(e.SafeState) > 0 {
		r.SafeState = e.SafeState
	}
	switch {
	case terminal:
		if err := s.resolveAlerts(ctx, tx, r, AlertInterrupted, AlertExpiring, AlertLong); err != nil {
			return err
		}
		if prev != next {
			return s.auditOp(ctx, tx, audit.SystemActor("hyperv"), "hyperv.operation_"+next, r, map[string]any{"was": prev})
		}
	case next == StateInterrupted || next == StateAdopted && e.State == "interrupted":
		if prev != next {
			if err := s.auditOp(ctx, tx, audit.SystemActor("hyperv"), "hyperv.operation_interrupted", r, nil); err != nil {
				return err
			}
		}
		return s.raiseInterrupted(ctx, tx, r, safeText(e.SafeState, "The operation was interrupted."))
	case prev == StateInterrupted || prev == StateUnknown:
		return s.resolveAlerts(ctx, tx, r, AlertInterrupted)
	}
	return nil
}

// refreshEnded writes onto a record that has ended, and is still marked to be read, the steps, outputs and safe state
// its journal entry ended with. Nothing else of the record changes.
func refreshEnded(ctx context.Context, tx pgx.Tx, r *Record, e Entry) error {
	last := e.SafeState
	if len(last) == 0 {
		last = r.SafeState
	}
	_, err := tx.Exec(ctx, `UPDATE hyperv_operations SET steps = $2::jsonb, outputs = coalesce($3::jsonb, outputs), safe_state = $4::jsonb,
			percent = $5, reread = false, last_observed_at = now() WHERE id = $1 AND reread`,
		r.ID, nullRaw(e.Steps), nullRaw(e.Outputs), settledSafe(r.Kind, r.State, last, errorText(e.Error)), min(max(e.Percent, 0), 100))
	return err
}

func safeText(raw json.RawMessage, def string) string {
	var ss struct {
		Text string `json:"text"`
	}
	if json.Unmarshal(raw, &ss) == nil && ss.Text != "" {
		return ss.Text
	}
	return def
}

func (s *Service) applyTombstone(ctx context.Context, tx pgx.Tx, t Tombstone, id uuid.UUID) error {
	r, err := loadForUpdate(ctx, tx, id)
	if err != nil || r == nil || !r.Open {
		return err
	}
	next := mapped(nil, t.State)
	if next == "" {
		return nil
	}
	if _, err := tx.Exec(ctx, `UPDATE hyperv_operations SET state = $2, epoch = greatest(epoch, $3), settled_at = now(), hold = false, reread = false, safe_state = $4::jsonb,
			last_observed_at = now() WHERE id = $1`, id, next, t.Epoch, settledSafe(r.Kind, next, r.SafeState, "")); err != nil {
		return err
	}
	if err := s.resolveAlerts(ctx, tx, r, AlertInterrupted, AlertExpiring, AlertLong); err != nil {
		return err
	}
	return s.auditOp(ctx, tx, audit.SystemActor("hyperv"), "hyperv.operation_"+next, r, map[string]any{"was": r.State, "from": "tombstone"})
}

// adopt makes a record for an operation the host lists and the server does not know (an updater rollback, a database
// restored from a backup, or a host that was managed by another server). It is audited, holds the device while it is
// open, and opens the alert when it is not ended.
func (s *Service) adopt(ctx context.Context, tx pgx.Tx, ev ResultEvent, st Status, e Entry, id uuid.UUID) error {
	next := mapped(nil, e.State)
	if next == "" {
		return nil
	}
	terminal := isTerminalEntry(e.State)
	state := next
	if !terminal {
		state = StateAdopted
	}
	var hours int
	var siteOK bool
	if err := tx.QueryRow(ctx, `SELECT o.hyperv_reboot_hold_hours, true FROM organizations o WHERE o.id = $1`, ev.OrgID).Scan(&hours, &siteOK); err != nil {
		return err
	}
	var settled any
	if terminal {
		settled = s.now()
	}
	host := e.HostName
	if host == "" {
		host = st.HostName
	}
	kind := e.Kind
	if kind == "" {
		kind = "unknown"
	}
	action := e.Action
	if action == "" {
		action = "hyperv.unknown"
	}
	steps, outputs, safe := nullRaw(e.Steps), nullRaw(e.Outputs), nullRaw(e.SafeState)
	if steps == nil {
		steps = []byte("[]")
	}
	if outputs == nil {
		outputs = []byte("[]")
	}
	parts := e.Parts
	if parts == nil {
		parts = []string{}
	}
	ceiling := int(HoldCeiling.Seconds())
	// An ended entry adopted from a summary has no steps: it is read once more by ID.
	reread := terminal && (len(e.Steps) == 0 || e.Steps[0] != '[')
	if terminal {
		safe = settledSafe(kind, state, e.SafeState, errorText(e.Error))
	}
	if _, err := tx.Exec(ctx, `INSERT INTO hyperv_operations (id, organization_id, site_id, device_id, kind, action, vm_id, vm_name, host_name, parts, steps, outputs,
			safe_state, percent, state, epoch, hold, hold_started_at, last_progress_at, hold_stalled_seconds, hold_ceiling_seconds, created_by_label, created_at,
			winmod_job_ids, progress_hash, last_observed_at, settled_at, adopted, detail, reread)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11::jsonb, $12::jsonb, $13::jsonb, $14, $15, $16, $17, now(), now(), $18, $19, 'found on the host', now(),
			$20, $21, now(), $22, true, $23, $24)`,
		id, ev.OrgID, ev.SiteID, ev.DeviceID, kind, action, e.VMID, e.VMName, host, parts, steps, outputs, safe, min(max(e.Percent, 0), 100), state, max(e.Epoch, 1),
		!terminal, max(hours, 1)*3600, ceiling, jobIDsOf(e), progressHash(e), settled, raw(map[string]any{"adopted": true}), reread); err != nil {
		return err
	}
	r, err := loadForUpdate(ctx, tx, id)
	if err != nil || r == nil {
		return err
	}
	if err := s.auditOp(ctx, tx, audit.SystemActor("hyperv"), "hyperv.operation_adopted", r,
		map[string]any{"note": "operation found on the host that the server did not know", "hostState": e.State}); err != nil {
		return err
	}
	if !terminal {
		return s.raiseInterrupted(ctx, tx, r, safeText(e.SafeState, "The server did not know this operation; the host lists it as "+e.State+"."))
	}
	return nil
}

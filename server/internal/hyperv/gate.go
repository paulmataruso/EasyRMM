package hyperv

import (
	"context"
	"encoding/json"
	"errors"
	"maps"
	"slices"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/cluster"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/guardian"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/migrate"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/network"
)

// AckEasyPatch is the extra confirmation of a tier 2 operation on a host whose EasyPatch agent will not wait for it.
const AckEasyPatch = "easypatch_no_wait"

// opData is what CheckOperation keeps for RecordOperation.
type opData struct {
	opID     uuid.UUID
	stalled  int
	reserved map[string]map[string]int64
	vmID     *string
	vmName   *string
	record   *Record
	// peer is what a two-host request (Hyper-V Replica, or a half of a pair) adds to its record: the other host, the detail and the audit
	// notes (replica_gate.go, pairs.go).
	peer *peerData
	// notes are what a control action adds to its audit row (guardian_import: the envelope's length and SHA-256, guardian_gate.go).
	notes map[string]any
}

// Gate returns the service as the jobs package's operation gate.
func (s *Service) Gate() winmod.OperationGate { return s }

var _ winmod.OperationGate = (*Service)(nil)

func str(m map[string]any, k string) string {
	v, _ := m[k].(string)
	return v
}

// CheckOperation is the preflight of an operation action, and the check of an action that works on an existing
// operation or deletes files. It runs in the job's transaction, before the job exists (plan section 1b.6).
func (s *Service) CheckOperation(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	switch {
	case req.Action.Control != "":
		return s.checkControl(ctx, tx, req)
	case isTrustChange(req.Action.Name):
		return s.checkTrust(ctx, tx, req)
	case req.Action.Name == cluster.StartAction:
		return s.checkRoleStart(ctx, tx, req)
	case req.Action.Name == cluster.StopAction, req.Action.Name == cluster.TurnOffAction:
		return s.checkRoleStart(ctx, tx, req)
	case req.Action.Name == network.NicSetAction:
		return s.checkClusterNic(ctx, tx, req)
	case req.Action.Name == cluster.MoveStorageAction:
		return s.checkClusterStorage(ctx, tx, req)
	case req.Action.Name == migrate.CheckAction:
		return s.checkMoveCheck(ctx, tx, req)
	case req.Action.Pair != nil:
		return s.checkPair(ctx, tx, req)
	case isReplicaOperation(req.Action.Name):
		return s.checkReplica(ctx, tx, req)
	case replicaGuarded(req.Action.Name):
		return s.checkReplicaPlain(ctx, tx, req)
	case req.Action.Name == generalSettingsAction:
		return s.checkRename(ctx, tx, req)
	case isOldCopyRemoval(req.Action.Name):
		return s.checkOldCopy(ctx, tx, req)
	case req.Action.Name == guardian.GrantAction:
		return s.checkTPMGrant(ctx, tx, req)
	case req.Action.Name == guardian.ReceiveAction:
		return s.checkGuardianReceive(ctx, tx, req)
	case req.Action.Name == guardian.SendAction:
		return s.checkGuardianSend(ctx, tx, req)
	case usesShare(req.Action.Name, req.Params):
		return s.checkShare(ctx, tx, req)
	case req.Action.Operation != "":
		return s.checkStart(ctx, tx, req)
	}
	// An action that deletes files, or lists what could be deleted, and starts no operation.
	inject := map[string]any{}
	if err := s.injectRegistered(ctx, req, inject); err != nil {
		return winmod.OperationCheck{}, err
	}
	return winmod.OperationCheck{Inject: inject}, nil
}

// generalSettingsAction changes a VM's general settings; with newName it renames the VM.
const generalSettingsAction = "hyperv.vm_set_general"

// checkRename refuses a rename while an operation is open on the virtual machine (or on the whole host): the operation's record and
// its later steps know the machine by the name it had. Any other change of the general settings passes. It records nothing.
func (s *Service) checkRename(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	if str(req.Params, "newName") == "" {
		return winmod.OperationCheck{}, nil
	}
	if err := lockHost(ctx, tx, req.Device.ID); err != nil {
		return winmod.OperationCheck{}, err
	}
	return winmod.OperationCheck{}, s.noOpenOperation(ctx, tx, req, uuid.Nil)
}

// lockHost serializes the operations of one computer in the transaction, so that two requests at once cannot both
// pass the checks.
func lockHost(ctx context.Context, tx pgx.Tx, device uuid.UUID) error {
	_, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, "hyperv:"+device.String())
	return err
}

// checkStart runs the preflight of an operation action and answers the server-only parameters.
func (s *Service) checkStart(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	a, dev := req.Action, req.Device
	opID, err := uuid.Parse(str(req.Params, "opId"))
	if err != nil {
		return winmod.OperationCheck{}, apperr.Invalid("params.opId", "Send the operation's ID.")
	}
	if err := lockHost(ctx, tx, dev.ID); err != nil {
		return winmod.OperationCheck{}, err
	}
	// An armed device change forbids the operation (revert_pending); asked under the host lock.
	if err := s.checkChange(ctx, tx, dev.ID, req); err != nil {
		return winmod.OperationCheck{}, err
	}
	// The same opId never makes a second job.
	var state string
	switch err := tx.QueryRow(ctx, `SELECT state FROM hyperv_operations WHERE id = $1`, opID).Scan(&state); {
	case err == nil:
		return winmod.OperationCheck{}, existsErr(opID, state)
	case !errors.Is(err, pgx.ErrNoRows):
		return winmod.OperationCheck{}, err
	}
	if err := s.preflight(ctx, tx, req, opID); err != nil {
		return winmod.OperationCheck{}, err
	}
	d := &opData{opID: opID, reserved: map[string]map[string]int64{}}
	if id := str(req.Params, "vmId"); id != "" {
		d.vmID = &id
	}
	if n := str(req.Params, "vmName"); n != "" {
		d.vmName = &n
	}
	// What this operation will write, and what the others already reserved on the same volumes.
	if a.Reserve != nil {
		own := map[string]int64{}
		for _, r := range a.Reserve(canonicalParams(req.Params)) {
			own[r.VolumeID] += r.Bytes
		}
		if len(own) > 0 {
			d.reserved[dev.ID.String()] = own
		}
	}
	others, err := reservedByOthers(ctx, tx, dev.ID, opID)
	if err != nil {
		return winmod.OperationCheck{}, err
	}
	inject := map[string]any{winmod.ParamReserved: others}
	var hours int
	if err := tx.QueryRow(ctx, `SELECT hyperv_reboot_hold_hours FROM organizations WHERE id = $1`, dev.Org).Scan(&hours); err != nil {
		return winmod.OperationCheck{}, err
	}
	d.stalled = hours * 3600
	inject[winmod.ParamHold] = map[string]any{"stalledLimitSeconds": d.stalled, "ceilingSeconds": int(HoldCeiling.Seconds())}
	if a.Registered {
		if err := s.injectRegistered(ctx, req, inject); err != nil {
			return winmod.OperationCheck{}, err
		}
	}
	return winmod.OperationCheck{Inject: inject, Data: d}, nil
}

func existsErr(id uuid.UUID, state string) error {
	e := apperr.Conflict("operation_exists", "This operation was already requested. Nothing was started a second time.")
	e.Fields = map[string]string{"opId": id.String(), "state": state}
	return e
}

// reservedByOthers sums the bytes the other open records reserve on this device, by volume.
func reservedByOthers(ctx context.Context, tx pgx.Tx, device, except uuid.UUID) (map[string]int64, error) {
	rows, err := tx.Query(ctx, `SELECT reserved->($1::text) FROM hyperv_operations
		WHERE settled_at IS NULL AND id <> $2 AND (device_id = $3 OR $3 = ANY (peer_device_ids)) AND reserved ? ($1::text)`, device.String(), except, device)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	sum := map[string]int64{}
	for rows.Next() {
		var one map[string]int64
		if err := rows.Scan(&one); err != nil {
			return nil, err
		}
		for vol, n := range one {
			sum[vol] += n
		}
	}
	return sum, rows.Err()
}

// checkControl checks a request that works on an existing operation: the record must exist on this computer, its state
// must allow the action, and the epoch must be the one the person saw.
func (s *Service) checkControl(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	a, dev := req.Action, req.Device
	if err := lockHost(ctx, tx, dev.ID); err != nil {
		return winmod.OperationCheck{}, err
	}
	if err := s.requireOnline(ctx, tx, dev.ID, "host_offline"); err != nil {
		return winmod.OperationCheck{}, err
	}
	chk := winmod.OperationCheck{Inject: map[string]any{}}
	var rec *Record
	if raw := str(req.Params, "opId"); raw != "" {
		id, err := uuid.Parse(raw)
		if err != nil {
			return chk, apperr.Invalid("params.opId", "Send the operation's ID.")
		}
		rec, err = scanRecord(tx.QueryRow(ctx, `SELECT `+recordColumns+recordFrom+` WHERE o.id = $1 FOR UPDATE OF o`, id))
		if errors.Is(err, pgx.ErrNoRows) || (err == nil && rec.DeviceID != dev.ID && !slices.Contains(rec.PeerDeviceIDs, dev.ID)) {
			return chk, apperr.NotFound()
		}
		if err != nil {
			return chk, err
		}
		chk.Data = &opData{opID: id, record: rec}
	}
	epoch := func() error {
		if rec == nil {
			return nil
		}
		n, ok := intParam(req.Params, "epoch")
		if !ok || n != rec.Epoch {
			return apperr.Conflict("stale_request", "This operation changed since you looked at it. Read it again before you act.")
		}
		return nil
	}
	switch a.Control {
	case winmod.ControlResume, winmod.ControlRollback:
		if rec == nil {
			return chk, apperr.Invalid("params.opId", "Send the operation's ID.")
		}
		if rec.State != StateInterrupted {
			return chk, apperr.Conflict("not_interrupted", "Only an interrupted operation can be resumed or rolled back.")
		}
		if err := epoch(); err != nil {
			return chk, err
		}
		if a.Control == winmod.ControlRollback {
			if err := s.injectRegistered(ctx, req, chk.Inject); err != nil {
				return chk, err
			}
		}
	case winmod.ControlClose:
		if rec == nil {
			return chk, apperr.Invalid("params.opId", "Send the operation's ID.")
		}
		if housekeeping, _ := req.Params["housekeeping"].(bool); housekeeping {
			// The server's own close of a record a person closed while the host was away: it only marks the host's
			// entry, so it is for a record that is closed here and waits for that, and for the server alone to send.
			if !req.Caller.IsSystem() {
				return chk, apperr.Invalid("params.housekeeping", "Only the server sends this.")
			}
			if rec.State != StateAbandoned || !rec.ClosePending {
				return chk, apperr.Conflict("not_closable", "Nothing is waiting to be marked on the host.")
			}
			return chk, epoch()
		}
		stuck := s.now().Sub(rec.LastProgressAt) >= ProgressWindow
		if !rec.Open || (rec.State != StateInterrupted && rec.State != StateUnknown && rec.State != StateAdopted && !stuck) {
			return chk, apperr.Conflict("not_closable", "This operation is still running and making progress. Wait, or cancel its job.")
		}
		if err := epoch(); err != nil {
			return chk, err
		}
	case winmod.ControlHoldRelease:
		if rec == nil {
			return chk, apperr.Invalid("params.opId", "Send the operation's ID.")
		}
	case winmod.ControlPairEnd:
		if rec == nil {
			return chk, apperr.Invalid("params.opId", "Send the operation's ID.")
		}
		if err := epoch(); err != nil {
			return chk, err
		}
		if err := s.checkPairEnd(ctx, tx, req, rec); err != nil {
			return chk, err
		}
	case winmod.ControlGuardianImport:
		if rec == nil {
			return chk, apperr.Invalid("params.opId", "Send the operation's ID.")
		}
		if err := epoch(); err != nil {
			return chk, err
		}
		if err := s.checkGuardianImport(ctx, tx, req, rec, &chk); err != nil {
			return chk, err
		}
	case winmod.ControlJobCancel:
		if err := epoch(); err != nil {
			return chk, err
		}
		// A job one of this computer's records names is tier 2; any other job is tier 3, with a step-up.
		jobID := str(req.Params, "jobId")
		var named bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM hyperv_operations WHERE device_id = $1 AND settled_at IS NULL AND $2 = ANY (winmod_job_ids))`,
			dev.ID, jobID).Scan(&named); err != nil {
			return chk, err
		}
		chk.StepUp = !named
	}
	return chk, nil
}

// canonicalParams gives Reserve the types Check gets: a whole number is an int64 (the gate decodes the request with json.Number), so no
// Reserve has to handle both. A number that is not whole is a float64; every other value is unchanged.
func canonicalParams(m map[string]any) map[string]any {
	out := make(map[string]any, len(m))
	for k, v := range m {
		if n, ok := v.(json.Number); ok {
			if i, err := n.Int64(); err == nil {
				v = i
			} else if f, err := n.Float64(); err == nil {
				v = f
			}
		}
		out[k] = v
	}
	return out
}

func intParam(m map[string]any, k string) (int, bool) {
	switch v := m[k].(type) {
	case json.Number:
		n, err := v.Int64()
		return int(n), err == nil
	case float64:
		return int(v), v == float64(int(v))
	case int:
		return v, true
	case int64:
		return int(v), true
	}
	return 0, false
}

// RecordOperation writes the operation's record in the job's transaction, or applies the effect of a control action.
func (s *Service) RecordOperation(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, chk winmod.OperationCheck, job uuid.UUID) error {
	a, dev := req.Action, req.Device
	switch {
	case a.Control == winmod.ControlHoldRelease:
		return s.releaseHold(ctx, tx, req, chk)
	case a.Control == winmod.ControlPairEnd:
		d, ok := chk.Data.(*opData)
		if !ok || d.record == nil {
			return nil
		}
		by := "person"
		if req.Caller.IsSystem() {
			by = "system"
		}
		if err := markPairEnding(ctx, tx, d.record.ID, by); err != nil {
			return err
		}
		notes := map[string]any{"jobId": job.String(), "epoch": d.record.Epoch, "by": by}
		// The server releases for two reasons: the move's verdict, or a send that never started. Only the first has a verdict.
		var judged map[string]any
		if by == "system" && json.Unmarshal(d.record.Detail, &judged) == nil && judged[detailVerdict] == nil {
			notes["reason"] = "no move started within the time a prepared destination waits"
		}
		return s.auditOp(ctx, tx, req.Caller.Actor, "hyperv.operation_pair_end", d.record, notes)
	case a.Control != "":
		if d, ok := chk.Data.(*opData); ok && d.record != nil {
			notes := map[string]any{"jobId": job.String(), "epoch": d.record.Epoch}
			maps.Copy(notes, d.notes)
			return s.auditOp(ctx, tx, req.Caller.Actor, "hyperv.operation_"+a.Control, d.record, notes)
		}
		return nil
	case a.Name == guardian.SendAction:
		return s.recordGuardianSend(ctx, tx, req, chk, job)
	case isOldCopyRemoval(a.Name):
		return s.recordOldCopy(ctx, tx, req, chk, job)
	case a.Name == replicaComplete || a.Name == replicaRollback:
		return s.recordFailoverEnd(ctx, tx, req, job)
	case isTrustChange(a.Name):
		d, ok := chk.Data.(*trustData)
		if !ok {
			return errors.New("hyperv: a trust change without its check")
		}
		return s.recordTrust(ctx, tx, req, d, job)
	case a.Operation == "":
		return nil
	}
	d, ok := chk.Data.(*opData)
	if !ok {
		return errors.New("hyperv: an operation without its check")
	}
	var run uuid.UUID
	if err := tx.QueryRow(ctx, `SELECT id FROM job_runs WHERE job_id = $1 AND device_id = $2`, job, dev.ID).Scan(&run); err != nil {
		return err
	}
	var createdBy *uuid.UUID
	if req.Caller.Actor.Type == audit.ActorUser {
		id := req.Caller.Actor.ID
		createdBy = &id
	}
	reserved := d.reserved
	if reserved == nil {
		reserved = map[string]map[string]int64{}
	}
	tag, err := tx.Exec(ctx, `INSERT INTO hyperv_operations (id, organization_id, site_id, device_id, kind, action, vm_id, vm_name, host_name, state,
			hold, hold_started_at, last_progress_at, hold_stalled_seconds, hold_ceiling_seconds, reserved, created_by, created_by_label, created_at, job_id, run_id)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, 'recorded', $10, now(), now(), $11, $12, $13, $14, $15, now(), $16, $17)
		ON CONFLICT (id) DO NOTHING`,
		d.opID, dev.Org, dev.Site, dev.ID, a.Operation, a.Name, d.vmID, d.vmName, dev.Name, !a.NoHold, d.stalled, int(HoldCeiling.Seconds()),
		raw(reserved), createdBy, truncate(req.Caller.Actor.Label, 320), job, run)
	if err != nil {
		var pg *pgconn.PgError
		if errors.As(err, &pg) && pg.Code == "23505" {
			return existsErr(d.opID, "")
		}
		return err
	}
	if tag.RowsAffected() == 0 {
		return existsErr(d.opID, "")
	}
	noted := map[string]any{"jobId": job.String(), "hold": !a.NoHold}
	if d.peer != nil {
		if err := d.peer.apply(ctx, tx, d.opID); err != nil {
			return err
		}
		maps.Copy(noted, d.peer.audit)
	}
	r, err := scanRecord(tx.QueryRow(ctx, `SELECT `+recordColumns+recordFrom+` WHERE o.id = $1`, d.opID))
	if err != nil {
		return err
	}
	return s.auditOp(ctx, tx, req.Caller.Actor, "hyperv.operation_recorded", r, noted)
}

func truncate(s string, n int) string {
	r := []rune(s)
	if len(r) > n {
		return string(r[:n])
	}
	return s
}

// releaseHold clears the server's hold in the transaction that creates the request (the host's hold is deleted by the
// action).
func (s *Service) releaseHold(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, chk winmod.OperationCheck) error {
	d, ok := chk.Data.(*opData)
	if !ok || d.record == nil {
		return nil
	}
	if _, err := tx.Exec(ctx, `UPDATE hyperv_operations SET hold = false, hold_released_by = $2 WHERE id = $1`, d.opID, truncate(req.Caller.Actor.Label, 320)); err != nil {
		return err
	}
	return s.auditOp(ctx, tx, req.Caller.Actor, "hyperv.hold_released", d.record, nil)
}

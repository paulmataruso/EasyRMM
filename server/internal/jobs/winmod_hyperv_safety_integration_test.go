//go:build integration

package jobs

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The Hyper-V failure safety on the server (ADR-0099 section 14, contract docs/notes/hyperv-safety-contract.md), through
// the real winmod path against a real PostgreSQL. The actions are stand-ins with the framework's shapes: the real ones are
// the host builder's.

const hvAgent = "1.0.0-rc.21"

func hvDecode(d json.RawMessage) (json.RawMessage, error) { return d, nil }

func hvAction(name string, edit func(*winmod.Action)) winmod.Action {
	script := "param()\n# test " + name + "\n"
	a := winmod.Action{
		Module: modules.HyperV, Name: name, Label: name, Version: 1, Script: script, ScriptSHA256: agentproto.HashScript(script),
		Permission: rbac.PermHyperVOperate, Timeout: 60, Keep: time.Hour, Decode: hvDecode, Changes: true,
		Params: []winmod.Param{{Name: "opId", Type: winmod.GUID, Required: true}},
	}
	edit(&a)
	return a
}

func vmParams() []winmod.Param {
	return []winmod.Param{{Name: "vmId", Type: winmod.GUID}, {Name: "vmName", Type: winmod.Name}, {Name: "size", Type: winmod.Int, Max: 1 << 40}}
}

func hvCatalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	acts := []winmod.Action{
		// Tier 2 operation: the VM's name is typed. Reserves `size` bytes on volume v1.
		hvAction("hyperv.t_op", func(a *winmod.Action) {
			a.Operation, a.Confirm, a.Subject = "write", true, "vmName"
			a.Params = append(a.Params, vmParams()...)
			a.Reserve = func(p map[string]any) []winmod.Reservation {
				v, _ := p["size"].(int64) // the canonical type, the same as Check gets
				return []winmod.Reservation{{VolumeID: "v1", Bytes: v}}
			}
		}),
		// Tier 3: needs a step-up.
		hvAction("hyperv.t_op3", func(a *winmod.Action) {
			a.Operation, a.Destructive, a.Subject, a.Permission = "write", true, "vmName", rbac.PermHyperVManage
			a.Params = append(a.Params, vmParams()...)
		}),
		// An operation that holds nothing.
		hvAction("hyperv.t_nohold", func(a *winmod.Action) {
			a.Operation, a.NoHold, a.Confirm, a.Subject = "job", true, true, "vmName"
			a.Params = append(a.Params, vmParams()...)
		}),
		// A host-wide operation.
		hvAction("hyperv.t_host", func(a *winmod.Action) {
			a.Operation, a.Confirm, a.Subject = "host_set", true, "vmName"
			a.Params = append(a.Params, vmParams()...)
		}),
		hvAction("hyperv.op_status", func(a *winmod.Action) {
			a.Changes, a.Freshness, a.Permission, a.Params = false, 5*time.Minute, rbac.PermHyperVView, []winmod.Param{{Name: "opIds", Type: winmod.Text, Max: 4000}}
		}),
		hvAction("hyperv.op_resume", func(a *winmod.Action) {
			a.Control, a.Confirm, a.Subject = winmod.ControlResume, true, "vmName"
			a.Params = append(a.Params, winmod.Param{Name: "epoch", Type: winmod.Int, Required: true, Max: 1 << 30}, winmod.Param{Name: "vmName", Type: winmod.Name, Required: true})
		}),
		hvAction("hyperv.op_rollback", func(a *winmod.Action) {
			a.Control, a.Destructive, a.Subject, a.Permission, a.Registered = winmod.ControlRollback, true, "vmName", rbac.PermHyperVManage, true
			a.Params = append(a.Params, winmod.Param{Name: "epoch", Type: winmod.Int, Required: true, Max: 1 << 30}, winmod.Param{Name: "vmName", Type: winmod.Name, Required: true})
		}),
		hvAction("hyperv.op_close", func(a *winmod.Action) {
			a.Control, a.Destructive, a.Subject, a.Permission = winmod.ControlClose, true, "vmName", rbac.PermHyperVDestroy
			a.Params = append(a.Params, winmod.Param{Name: "epoch", Type: winmod.Int, Required: true, Max: 1 << 30}, winmod.Param{Name: "vmName", Type: winmod.Name},
				winmod.Param{Name: "housekeeping", Type: winmod.Bool})
		}),
		hvAction("hyperv.hold_release", func(a *winmod.Action) {
			a.Control, a.Destructive, a.Subject, a.SubjectIsDeviceName, a.Permission = winmod.ControlHoldRelease, true, "computerName", true, rbac.PermHyperVDestroy
			a.Params = append(a.Params, winmod.Param{Name: "computerName", Type: winmod.Name, Required: true})
		}),
		hvAction("hyperv.job_cancel", func(a *winmod.Action) {
			a.Control, a.Confirm, a.Subject, a.Permission = winmod.ControlJobCancel, true, "jobId", rbac.PermHyperVOperate
			a.Params = []winmod.Param{{Name: "jobId", Type: winmod.Text, Required: true, Max: 100}}
		}),
		// Deletes files, and starts no operation.
		hvAction("hyperv.t_delete", func(a *winmod.Action) {
			a.Registered, a.Destructive, a.Subject, a.Permission = true, true, "vmName", rbac.PermHyperVDestroy
			a.Params = []winmod.Param{{Name: "vmName", Type: winmod.Name, Required: true}}
		}),
	}
	cat, err := winmod.NewCatalog(acts...)
	if err != nil {
		t.Fatal(err)
	}
	return cat
}

type testWriter struct{ t *testing.T }

func (w testWriter) Write(p []byte) (int, error) {
	w.t.Log(strings.TrimSpace(string(p)))
	return len(p), nil
}

type fakePatch struct {
	linked, holds, restart bool
}

func (p fakePatch) HoldCapability(context.Context, uuid.UUID) (bool, bool, error) {
	return p.linked, p.holds, nil
}
func (p fakePatch) RestartActive(context.Context, uuid.UUID) (bool, error) { return p.restart, nil }

type hvFixture struct {
	*fixture
	hv     *hyperv.Service
	dev    uuid.UUID
	tech   access.Caller
	admin  access.Caller
	starts int
}

const (
	vmA = "11111111-1111-4111-8111-111111111111"
	vmB = "22222222-2222-4222-8222-222222222222"
)

func hvFixtureNew(t *testing.T) *hvFixture {
	t.Helper()
	f := newFixture(t)
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: raw})
	if err != nil {
		t.Fatal(err)
	}
	cat := hvCatalog(t)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	if testing.Verbose() {
		log = slog.New(slog.NewTextHandler(testWriter{t}, &slog.HandlerOptions{Level: slog.LevelDebug}))
	}
	f.svc.SetWinmod(cat, modules.New(f.db, audit.New(f.db, time.Now), log), sealer)
	f.svc.SetStepUp(stepUpStub{})
	h := &hvFixture{fixture: f}
	h.hv = hyperv.New(f.db, f.svc.audit, cat, func(ctx context.Context, c access.Caller, device uuid.UUID, action string, params json.RawMessage) error {
		h.starts++
		_, err := f.svc.RunWinmod(ctx, c, WinmodInput{DeviceID: device, Action: action, Params: params, Automatic: true})
		return err
	}, log)
	hyperv.MinAgentVersion = "1.0.0-rc.21"
	f.svc.SetOperationGate(h.hv.Gate())
	f.svc.OnWinmodResult(func(ctx context.Context, tx pgx.Tx, ev WinmodResultEvent) error {
		if ev.Action.Module != modules.HyperV {
			return nil
		}
		return h.hv.OnResult(ctx, tx, hyperv.ResultEvent{Action: ev.Action, RunID: ev.RunID, DeviceID: ev.DeviceID, OrgID: ev.OrgID, SiteID: ev.SiteID,
			Result: ev.Result, Params: ev.Params})
	})
	h.dev = f.winmodDevice("HV-HOST", "windows")
	h.setVersion(h.dev, hvAgent)
	h.tech = f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	h.admin = f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	return h
}

// setVersion sets the agent's version and has it say again what it accepts (a new build must).
func (h *hvFixture) setVersion(dev uuid.UUID, v string) {
	h.t.Helper()
	h.exec(`UPDATE devices SET agent_version = $2 WHERE id = $1`, dev, v)
	if _, err := h.svc.Poll(h.ctx, dev, []string{agentproto.CapJobPwsh, agentproto.CapJobParams}); err != nil {
		h.t.Fatal(err)
	}
}

func (h *hvFixture) op(c access.Caller, opID uuid.UUID, vm string, extra string) (*WinmodRun, error) {
	p := fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1"%s}`, opID, vm, extra)
	return h.svc.RunWinmod(h.ctx, c, WinmodInput{DeviceID: h.dev, Action: "hyperv.t_op", Params: json.RawMessage(p), Confirm: "hyperv.t_op:guest-1"})
}

func (h *hvFixture) mustOp(c access.Caller, opID uuid.UUID, vm string, extra string) *WinmodRun {
	h.t.Helper()
	r, err := h.op(c, opID, vm, extra)
	if err != nil {
		h.t.Fatalf("starting %s: %v", opID, err)
	}
	return r
}

func (h *hvFixture) state(op uuid.UUID) string {
	return h.str(`SELECT state FROM hyperv_operations WHERE id = $1`, op)
}

// complete delivers the next queued run of the device and has the agent report stdout as its result.
func (h *hvFixture) complete(dev uuid.UUID, run uuid.UUID, stdout string) {
	h.t.Helper()
	resp, err := h.svc.Poll(h.ctx, dev, []string{agentproto.CapJobPwsh, agentproto.CapJobParams})
	if err != nil || len(resp.Jobs) == 0 {
		h.t.Fatalf("poll %+v, %v", resp, err)
	}
	if st, err := h.svc.Start(h.ctx, dev, run); err != nil || !st.Proceed {
		h.t.Fatal(st, err)
	}
	if err := h.svc.Result(h.ctx, dev, run, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: stdout}); err != nil {
		h.t.Fatal(err)
	}
}

func hvLine(ok bool, data, errJSON string) string {
	if data == "" {
		data = "null"
	}
	if errJSON == "" {
		errJSON = "null"
	}
	return fmt.Sprintf("%s{\"ok\":%t,\"version\":1,\"data\":%s,\"error\":%s}\n", winmod.ResultPrefix, ok, data, errJSON)
}

// status makes op_status report the entries and has the result recorded, through the real path.
func (h *hvFixture) status(dev uuid.UUID, entries, tombstones string, truncated int, missing ...uuid.UUID) {
	h.t.Helper()
	run, err := h.svc.RunWinmod(h.ctx, access.System("test"), WinmodInput{DeviceID: dev, Action: "hyperv.op_status", Automatic: true})
	if err != nil {
		h.t.Fatal(err)
	}
	names, err := json.Marshal(append([]uuid.UUID{}, missing...))
	if err != nil {
		h.t.Fatal(err)
	}
	data := fmt.Sprintf(`{"schemaVersion":1,"generatedAt":"2026-12-05T14:03:22.418Z","hostName":"HV-HOST","bootTime":"2026-12-05T13:58:40.000Z","entries":%s,"tombstones":%s,"holds":[],"truncated":{"entries":%d,"tombstones":0},"missing":%s}`,
		entries, tombstones, truncated, names)
	h.complete(dev, run.RunID, hvLine(true, data, ""))
}

// jobParams reads the parameters a job carries and will sign.
func (h *hvFixture) jobParams(job uuid.UUID) map[string]any {
	h.t.Helper()
	var m map[string]any
	if err := json.Unmarshal([]byte(h.str(`SELECT params::text FROM jobs WHERE id = $1`, job)), &m); err != nil {
		h.t.Fatal(err)
	}
	return m
}

func jsonOf(v any) string { b, _ := json.Marshal(v); return string(b) }

func entry(op uuid.UUID, state string, extra string) string {
	return fmt.Sprintf(`{"opId":%q,"kind":"write","action":"hyperv.t_op","vmId":%q,"vmName":"guest-1","hostName":"HV-HOST","state":%q,"epoch":1,"revision":2,"percent":10,"steps":[{"name":"job","state":"running","percent":10}]%s}`,
		op, vmA, state, extra)
}

func codeOf(t *testing.T, err error) string {
	t.Helper()
	e, ok := apperr.As(err)
	if !ok {
		t.Fatalf("not an app error: %v", err)
	}
	return e.Code
}

// The record is inserted in the job's transaction; the same opId gets 409 and no second job; a caller cannot send the
// server-only parameters, and the injected ones are inside the signed parameters.
func TestHyperVSafetyRecordGateAndReservedParameters(t *testing.T) {
	h := hvFixtureNew(t)
	op := uuid.New()
	run, err := h.op(h.tech, op, vmA, `,"size":1000`)
	if err != nil {
		e, _ := apperr.As(err)
		t.Fatalf("%v %v", err, e.Fields)
	}
	if st := h.state(op); st != "recorded" {
		t.Errorf("state %s", st)
	}
	if h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND job_id = $2 AND run_id = $3 AND hold`, op, run.JobID, run.RunID) != 1 {
		t.Error("the record does not name its job and run, or does not hold")
	}
	// The injected parameters are in the job's signed params.
	p := h.jobParams(run.JobID)
	if jsonOf(p["_hold"]) != `{"ceilingSeconds":604800,"stalledLimitSeconds":28800}` || jsonOf(p["_reserved"]) != `{}` || p["opId"] != op.String() {
		t.Errorf("params %v", p)
	}
	// The same opId: 409 with the record's ID and state, and no second job.
	jobsBefore := h.count(`SELECT count(*) FROM jobs`)
	_, err = h.op(h.tech, op, vmA, `,"size":1000`)
	if e, _ := apperr.As(err); e == nil || e.Kind != apperr.KindConflict || e.Code != "operation_exists" || e.Fields["opId"] != op.String() {
		t.Errorf("a second request with the same opId: %v", err)
	}
	if h.count(`SELECT count(*) FROM jobs`) != jobsBefore || h.count(`SELECT count(*) FROM hyperv_operations`) != 1 {
		t.Error("a second request left a job or a record")
	}
	// A caller cannot send a server-only parameter, whatever the action.
	for _, k := range []string{"_reserved", "_registeredVmIds", "_hold", "_other"} {
		_, err := h.op(h.tech, uuid.New(), vmA, fmt.Sprintf(`,%q:{}`, k))
		if e, _ := apperr.As(err); e == nil || e.Kind != apperr.KindInvalid || e.Code != winmod.ReservedParameterCode {
			t.Errorf("%s: %v", k, err)
		}
	}
	if _, err := h.svc.RunWinmod(h.ctx, h.admin, WinmodInput{DeviceID: h.dev, Action: "hyperv.t_delete",
		Params: json.RawMessage(`{"vmName":"x","_registeredVmIds":["` + vmB + `"]}`), Confirm: "hyperv.t_delete:x"}); codeOf(t, err) != winmod.ReservedParameterCode {
		t.Errorf("the delete action took a forged list: %v", err)
	}
	// A step-up that fails rolls the record back with the job.
	h.svc.SetStepUp(stepUpStub{err: errors.New("too old")})
	before := h.count(`SELECT count(*) FROM hyperv_operations`)
	if _, err := h.svc.RunWinmod(h.ctx, h.admin, WinmodInput{DeviceID: h.dev, Action: "hyperv.t_op3",
		Params: json.RawMessage(fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1"}`, uuid.New(), vmB)), Confirm: "hyperv.t_op3:guest-1"}); err == nil {
		t.Error("tier 3 without a step-up was accepted")
	}
	if h.count(`SELECT count(*) FROM hyperv_operations`) != before {
		t.Error("a failed step-up left a record")
	}
	h.svc.SetStepUp(stepUpStub{})
}

// An operation action never runs without the gate.
func TestHyperVSafetyNoGateNoOperation(t *testing.T) {
	h := hvFixtureNew(t)
	h.svc.operations = nil
	_, err := h.op(h.tech, uuid.New(), vmA, "")
	if codeOf(t, err) != "operations_unavailable" {
		t.Errorf("%v", err)
	}
	if h.count(`SELECT count(*) FROM jobs WHERE kind = 'winmod'`) != 0 {
		t.Error("a job was made")
	}
}

// The preflight: each refusal is made before a job and a record exist.
func TestHyperVSafetyPreflight(t *testing.T) {
	h := hvFixtureNew(t)
	refuse := func(want string, f func() error) {
		t.Helper()
		jobs0, recs0 := h.count(`SELECT count(*) FROM jobs`), h.count(`SELECT count(*) FROM hyperv_operations`)
		if code := codeOf(t, f()); code != want {
			t.Errorf("want %s, got %s", want, code)
		}
		if h.count(`SELECT count(*) FROM jobs`) != jobs0 || h.count(`SELECT count(*) FROM hyperv_operations`) != recs0 {
			t.Errorf("%s left a job or a record", want)
		}
	}
	start := func(vm string) func() error {
		return func() error { _, err := h.op(h.tech, uuid.New(), vm, ""); return err }
	}
	// host_offline: not heard for five minutes.
	h.exec(`UPDATE devices SET agent_last_seen_at = now() - interval '5 minutes' WHERE id = $1`, h.dev)
	refuse("host_offline", start(vmA))
	h.exec(`UPDATE devices SET agent_last_seen_at = now() WHERE id = $1`, h.dev)
	// agent_too_old.
	h.setVersion(h.dev, "1.0.0-rc.20")
	refuse("agent_too_old", start(vmA))
	h.setVersion(h.dev, "1.0.0")
	if _, err := h.op(h.tech, uuid.New(), vmB, ""); err != nil {
		t.Errorf("a release is newer than its candidates: %v", err)
	}
	// vm_operation_open: the same VM; another VM is fine; a host-wide operation conflicts with any.
	first := uuid.New()
	if _, err := h.op(h.tech, first, vmA, ""); err != nil {
		t.Fatal(err)
	}
	refuse("vm_operation_open", start(vmA))
	if _, err := h.op(h.tech, uuid.New(), "33333333-3333-4333-8333-333333333333", ""); err != nil {
		t.Errorf("another VM: %v", err)
	}
	refuse("vm_operation_open", func() error {
		_, err := h.svc.RunWinmod(h.ctx, h.tech, WinmodInput{DeviceID: h.dev, Action: "hyperv.t_host",
			Params: json.RawMessage(fmt.Sprintf(`{"opId":%q,"vmName":"guest-1"}`, uuid.New())), Confirm: "hyperv.t_host:guest-1"})
		return err
	})
	h.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now(), hold = false`)
	// restart_pending: each source.
	hostWide := func() error { _, err := h.op(h.tech, uuid.New(), vmA, ""); return err }
	restart, err := h.svc.CreateMaintenanceJob(h.ctx, h.tech, MaintenanceInput{DeviceIDs: []uuid.UUID{h.dev}, Platform: "windows", Maintenance: Maintenance{Action: MaintRestart}})
	if err != nil {
		t.Fatal(err)
	}
	// A restart that is queued has not been sent: not pending yet.
	if err := hostWide(); err != nil {
		t.Errorf("a queued restart: %v", err)
	}
	h.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now(), hold = false`)
	h.exec(`UPDATE job_runs SET status = 'sent', sent_at = now(), deliveries = 1 WHERE job_id = $1`, restart.ID)
	refuse("restart_pending", hostWide)
	h.exec(`UPDATE job_runs SET status = 'succeeded', finished_at = now() - interval '9 minutes' WHERE job_id = $1`, restart.ID)
	refuse("restart_pending", hostWide)
	h.exec(`UPDATE job_runs SET finished_at = now() - interval '11 minutes' WHERE job_id = $1`, restart.ID)
	h.exec(`INSERT INTO device_expected_offline (device_id, until_at, reason, job_id) VALUES ($1, now() + interval '5 minutes', 'Scheduled restart.', $2)`, h.dev, restart.ID)
	refuse("restart_pending", hostWide)
	h.exec(`DELETE FROM device_expected_offline`)
	h.hv.SetPatching(fakePatch{restart: true})
	refuse("restart_pending", hostWide)
	// The EasyPatch agent: tier 3 is refused without the capability; tier 2 asks for an extra confirmation.
	h.hv.SetPatching(fakePatch{linked: true})
	refuse("easypatch_agent_too_old", func() error {
		_, err := h.svc.RunWinmod(h.ctx, h.admin, WinmodInput{DeviceID: h.dev, Action: "hyperv.t_op3",
			Params: json.RawMessage(fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1"}`, uuid.New(), vmA)), Confirm: "hyperv.t_op3:guest-1"})
		return err
	})
	refuse("easypatch_confirm", hostWide)
	ack := WinmodInput{DeviceID: h.dev, Action: "hyperv.t_op", Acks: []string{hyperv.AckEasyPatch}, Confirm: "hyperv.t_op:guest-1",
		Params: json.RawMessage(fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1"}`, uuid.New(), vmA))}
	if _, err := h.svc.RunWinmod(h.ctx, h.tech, ack); err != nil {
		t.Errorf("tier 2 with the extra confirmation: %v", err)
	}
	h.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now(), hold = false`)
	h.hv.SetPatching(fakePatch{linked: true, holds: true})
	if err := hostWide(); err != nil {
		t.Errorf("an agent that waits: %v", err)
	}
	// A cluster node refuses its host-wide changes: from the last status the server read.
	h.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now(), hold = false`)
	h.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', 'hyperv.inventory', '', now(), false, $2)`,
		h.dev, `{"total":1,"truncated":false,"vms":[{"id":"`+vmA+`","name":"guest-1","state":"running","clustered":true}]}`)
	refuse("clustered_vm", hostWide)
}

// Reservations: the bytes of the open records on the same volume are summed and sent to the next operation.
func TestHyperVSafetyReservations(t *testing.T) {
	h := hvFixtureNew(t)
	if _, err := h.op(h.tech, uuid.New(), vmA, `,"size":1000`); err != nil {
		t.Fatal(err)
	}
	second, err := h.op(h.tech, uuid.New(), vmB, `,"size":250`)
	if err != nil {
		t.Fatal(err)
	}
	if got := jsonOf(h.jobParams(second.JobID)["_reserved"]); got != `{"v1":1000}` {
		t.Errorf("the second operation was not told what the first reserved: %s", got)
	}
	third, err := h.op(h.tech, uuid.New(), "33333333-3333-4333-8333-333333333333", `,"size":1`)
	if err != nil {
		t.Fatal(err)
	}
	if got := jsonOf(h.jobParams(third.JobID)["_reserved"]); got != `{"v1":1250}` {
		t.Errorf("reservations are not summed: %s", got)
	}
	// An ended operation reserves nothing.
	h.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now(), hold = false`)
	fourth, err := h.op(h.tech, uuid.New(), vmA, `,"size":1`)
	if err != nil {
		t.Fatal(err)
	}
	if got := jsonOf(h.jobParams(fourth.JobID)["_reserved"]); got != `{}` {
		t.Errorf("an ended operation still reserves: %s", got)
	}
}

// not_started only for a run that never started; a delivered run that left no journal entry is unknown; a redelivery does
// not give not_started; settlement is from the journal; and a refusal before the journal is not_started.
func TestHyperVSafetySettlement(t *testing.T) {
	h := hvFixtureNew(t)

	// 1. Expired undelivered: not_started.
	a := uuid.New()
	ra := h.mustOp(h.tech, a, vmA, "")
	h.exec(`UPDATE job_runs SET status = 'expired', finished_at = now() WHERE id = $1`, ra.RunID)
	if err := h.hv.Tick(h.ctx); err != nil {
		t.Fatal(err)
	}
	if h.state(a) != "not_started" {
		t.Errorf("expired undelivered: %s", h.state(a))
	}
	// 2. Canceled before it was sent: not_started.
	b := uuid.New()
	rb := h.mustOp(h.tech, b, vmA, "")
	if _, err := h.svc.CancelRun(h.ctx, h.admin, rb.RunID); err != nil {
		t.Fatal(err)
	}
	if err := h.hv.Tick(h.ctx); err != nil {
		t.Fatal(err)
	}
	if h.state(b) != "not_started" {
		t.Errorf("canceled before it was sent: %s", h.state(b))
	}
	// 3. A refusal before the journal write is not_started, from the result.
	c := uuid.New()
	rc := h.mustOp(h.tech, c, vmA, "")
	h.complete(h.dev, rc.RunID, hvLine(false, "", `{"code":"insufficient_space","message":"No room."}`))
	if h.state(c) != "not_started" {
		t.Errorf("refused before the journal: %s", h.state(c))
	}
	// 3b. Every refusal code a starting script gives before the journal write settles as not_started.
	for _, code := range []string{"runner_unavailable", "insufficient_space", "switch_missing", "vm_busy", "vhd_busy", "exists", "path_refused", "staging_path",
		"vm_must_be_off", "vm_state", "not_found", "clustered_vm", "access_denied", "not_supported", "module_missing", "hyperv_not_running", "os_unsupported",
		"jobs_running", "restart_pending", "clustered_host", "iso_missing", "parent_missing", "insufficient_memory", "not_dynamic", "not_larger",
		"below_minimum", "vhd_is_parent", "checkpoint_busy", "checkpoints_disabled", "same_folder"} {
		id := uuid.New()
		r := h.mustOp(h.tech, id, vmA, "")
		h.complete(h.dev, r.RunID, hvLine(false, "", `{"code":"`+code+`","message":"No."}`))
		if h.state(id) != "not_started" {
			t.Errorf("a refusal %s before the journal: %s", code, h.state(id))
		}
	}
	// 4. Delivered, finished, and the host has no entry: unknown, never not_started.
	d := uuid.New()
	rd := h.mustOp(h.tech, d, vmA, "")
	h.complete(h.dev, rd.RunID, hvLine(true, `{"opId":"`+d.String()+`","jobId":null,"state":"running","revision":1,"epoch":1,"alreadyStarted":false}`, ""))
	// The start result is the host's word that the entry exists, but only the journal settles: a read with no entry says unknown.
	if h.state(d) != "running" {
		t.Errorf("after the start result: %s", h.state(d))
	}
	h.status(h.dev, `[]`, `[]`, 0)
	if h.state(d) != "unknown" {
		t.Errorf("a started operation the host does not list: %s", h.state(d))
	}
	if h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND hold AND settled_at IS NULL`, d) != 1 {
		t.Error("an unknown operation does not hold")
	}
	// 5. A redelivery that ended after the agent never took it: the run is final and delivered, so unknown, not not_started.
	e := uuid.New()
	re := h.mustOp(h.tech, e, vmB, "")
	h.exec(`UPDATE job_runs SET status = 'sent', sent_at = now() - interval '10 minutes', deliveries = 3 WHERE id = $1`, re.RunID)
	h.exec(`UPDATE job_runs SET status = 'failed', finished_at = now(), error = 'The agent did not take it after 3 deliveries.' WHERE id = $1`, re.RunID)
	if err := h.hv.Tick(h.ctx); err != nil {
		t.Fatal(err)
	}
	if h.state(e) == "not_started" {
		t.Error("a delivered run became not_started")
	}
	h.status(h.dev, `[]`, `[]`, 0)
	if h.state(e) != "unknown" {
		t.Errorf("redelivered and ended with no entry: %s", h.state(e))
	}
	// 6. The journal settles: unknown follows what the next read finds.
	h.status(h.dev, "["+entry(e, "running", "")+"]", `[]`, 0)
	if h.state(e) != "running" {
		t.Errorf("unknown, then the entry is found: %s", h.state(e))
	}
	h.status(h.dev, "["+entry(e, "succeeded", "")+"]", `[]`, 0)
	if h.state(e) != "succeeded" || h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND NOT hold AND settled_at IS NOT NULL`, e) != 1 {
		t.Errorf("succeeded: %s", h.state(e))
	}
	// A tombstone settles an operation the full entry no longer exists for.
	f := uuid.New()
	rf := h.mustOp(h.tech, f, vmB, "")
	h.complete(h.dev, rf.RunID, hvLine(true, `{"opId":"`+f.String()+`","jobId":null,"state":"running","revision":1,"epoch":1,"alreadyStarted":false}`, ""))
	h.status(h.dev, `[]`, fmt.Sprintf(`[{"opId":%q,"kind":"write","state":"failed","epoch":2}]`, f), 0)
	if h.state(f) != "failed" {
		t.Errorf("a tombstone: %s", h.state(f))
	}
	// A watcher restart re-sends nothing: with nothing open, a pass starts no read.
	reads := h.count(`SELECT count(*) FROM jobs WHERE kind = 'winmod' AND winmod->>'action' = 'hyperv.op_status'`)
	h.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now(), hold = false WHERE settled_at IS NULL`)
	for range 3 {
		if err := h.hv.Tick(h.ctx); err != nil {
			t.Fatal(err)
		}
	}
	if h.count(`SELECT count(*) FROM jobs WHERE kind = 'winmod' AND winmod->>'action' = 'hyperv.op_status'`) != reads {
		t.Error("the watcher read a host with nothing open")
	}
}

// The watcher reads a host that has an open record once, and does not start a second read while one is on its way.
func TestHyperVSafetyWatcherReads(t *testing.T) {
	h := hvFixtureNew(t)
	op := uuid.New()
	r := h.mustOp(h.tech, op, vmA, "")
	h.complete(h.dev, r.RunID, hvLine(true, `{"opId":"`+op.String()+`","jobId":null,"state":"running","revision":1,"epoch":1,"alreadyStarted":false}`, ""))
	h.exec(`DELETE FROM hyperv_host_reads`)
	reads := func() int {
		return h.count(`SELECT count(*) FROM jobs WHERE kind = 'winmod' AND winmod->>'action' = 'hyperv.op_status'`)
	}
	before := reads()
	for range 3 {
		if err := h.hv.Tick(h.ctx); err != nil {
			t.Fatal(err)
		}
	}
	if reads() != before+1 {
		t.Errorf("three passes started %d reads (%d starts)", reads()-before, h.starts)
	}
}

// Adoption: an entry with no record makes an adopted record, audited, held, with the alert; and a simulated updater
// rollback starts a read on every Hyper-V host.
func TestHyperVSafetyAdoptionAndRollback(t *testing.T) {
	h := hvFixtureNew(t)
	op := uuid.New()
	h.status(h.dev, "["+entry(op, "interrupted", `,"safeState":{"code":"write.after.job","text":"A partial copy is in the staging folder."}`)+"]", `[]`, 0)
	if h.state(op) != "adopted" {
		t.Fatalf("an unknown interrupted entry: %s", h.state(op))
	}
	if h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND adopted AND hold`, op) != 1 {
		t.Error("an adopted record does not hold")
	}
	if h.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.operation_adopted' AND target_id = $1`, op.String()) != 1 {
		t.Error("the adoption is not audited")
	}
	if h.count(`SELECT count(*) FROM alerts WHERE kind = 'hyperv_operation_interrupted' AND subject = $1 AND status <> 'resolved'`, op.String()) != 1 {
		t.Error("no alert for an adopted operation that is open")
	}
	// An adopted record stays adopted while the entry is open, and follows the journal when it ends.
	h.status(h.dev, "["+entry(op, "running", "")+"]", `[]`, 0)
	if h.state(op) != "adopted" {
		t.Errorf("adopted and still open: %s", h.state(op))
	}
	h.status(h.dev, "["+entry(op, "succeeded", "")+"]", `[]`, 0)
	if h.state(op) != "succeeded" || h.count(`SELECT count(*) FROM alerts WHERE subject = $1 AND status <> 'resolved'`, op.String()) != 0 {
		t.Errorf("adopted, then ended: %s", h.state(op))
	}
	// An ended entry the server never knew is a closed adopted record: no hold, no alert.
	ended := uuid.New()
	h.status(h.dev, "["+entry(ended, "failed", "")+"]", `[]`, 0)
	if h.state(ended) != "failed" || h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND NOT hold AND adopted`, ended) != 1 {
		t.Errorf("an ended entry found: %s", h.state(ended))
	}

	// An updater rollback: its audit row is newer than the last reconcile time.
	second := h.winmodDevice("HV-HOST-2", "windows")
	h.exec(`INSERT INTO hyperv_host_reads (device_id, read_at) VALUES ($1, now() - interval '1 hour')`, second)
	h.exec(`UPDATE hyperv_reconcile SET reconciled_at = now() - interval '1 day'`)
	reads := func(dev uuid.UUID) int {
		return h.count(`SELECT count(*) FROM job_runs r JOIN jobs j ON j.id = r.job_id WHERE r.device_id = $1 AND j.winmod->>'action' = 'hyperv.op_status'`, dev)
	}
	r0, d0 := reads(second), reads(h.dev)
	if err := h.hv.Tick(h.ctx); err != nil {
		t.Fatal(err)
	}
	if reads(second) != r0 {
		t.Error("a read started with no rollback")
	}
	h.exec(`SELECT easyrmm_audit_append(now(), 'system', NULL, 'easyrmm-updater', NULL, NULL, NULL, 'updater.rolled_back', 'version', 'x', 'success', NULL, '', '{}'::jsonb)`)
	if err := h.hv.Tick(h.ctx); err != nil {
		t.Fatal(err)
	}
	if reads(second) != r0+1 || reads(h.dev) != d0+1 {
		t.Errorf("after a rollback: %d and %d new reads", reads(second)-r0, reads(h.dev)-d0)
	}
	// It reads once, not at every pass.
	if err := h.hv.Tick(h.ctx); err != nil {
		t.Fatal(err)
	}
	if reads(second) != r0+1 {
		t.Error("the rollback read was repeated")
	}
}

// A refusal the script flags notStarted is not_started whatever its code; without the flag an unlisted code waits for
// the journal; and a record an earlier release left unknown, whose refusal says nothing started, is freed by the next
// whole read, with its alert resolved.
func TestHyperVSafetyRefusalNotStarted(t *testing.T) {
	h := hvFixtureNew(t)
	refuse := func(vm, errJSON string) uuid.UUID {
		id := uuid.New()
		r := h.mustOp(h.tech, id, vm, "")
		h.complete(h.dev, r.RunID, hvLine(false, "", errJSON))
		return id
	}
	flagged := refuse(vmA, `{"code":"some_new_refusal","message":"No.","notStarted":true}`)
	if h.state(flagged) != "not_started" {
		t.Errorf("a flagged refusal: %s", h.state(flagged))
	}
	// A code that only the journal can decide is left to it, flag or not.
	again := refuse(vmA, `{"code":"already_started","message":"No.","notStarted":true}`)
	if h.state(again) != "sent" {
		t.Errorf("already_started: %s", h.state(again))
	}
	h.exec(`UPDATE hyperv_operations SET state = 'not_started', settled_at = now(), hold = false WHERE id = $1`, again)

	// An earlier release stored the refusal and left the record: first unlisted here, so it goes unknown as before.
	stuck := refuse(vmA, `{"code":"some_new_refusal","message":"No."}`)
	if h.state(stuck) != "sent" {
		t.Errorf("an unflagged unlisted refusal: %s", h.state(stuck))
	}
	h.status(h.dev, `[]`, `[]`, 0)
	alerts := func(open string) int {
		return h.count(`SELECT count(*) FROM alerts WHERE kind = 'hyperv_operation_interrupted' AND subject = $1 AND status `+open+` 'resolved'`, stuck.String())
	}
	if h.state(stuck) != "unknown" || alerts("<>") != 1 {
		t.Fatalf("with no entry: %s, %d open alerts", h.state(stuck), alerts("<>"))
	}
	// The stored result becomes the one the stuck servers hold: a code this release lists, and no flag.
	h.asOwner(`UPDATE winmod_run_results SET error = '{"code":"folder_missing","message":"No folder."}'
		WHERE run_id = (SELECT run_id FROM hyperv_operations WHERE id = $1)`, stuck)
	h.status(h.dev, `[]`, `[]`, 1)
	if h.state(stuck) != "unknown" {
		t.Errorf("a cut answer must not settle it: %s", h.state(stuck))
	}
	h.status(h.dev, `[]`, `[]`, 0)
	if h.state(stuck) != "not_started" || h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND NOT hold AND settled_at IS NOT NULL`, stuck) != 1 {
		t.Errorf("a stuck unknown record: %s", h.state(stuck))
	}
	if alerts("<>") != 0 || alerts("=") != 1 {
		t.Errorf("its alert: %d open, %d resolved", alerts("<>"), alerts("="))
	}
	if h.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.operation_not_started' AND target_id = $1`, stuck.String()) != 1 {
		t.Error("no audit row for the settlement")
	}
	// The same from sent: the first read after the upgrade settles it without going through unknown.
	sent := refuse(vmA, `{"code":"some_new_refusal","message":"No."}`)
	h.asOwner(`UPDATE winmod_run_results SET error = '{"code":"folder_missing","message":"No folder."}'
		WHERE run_id = (SELECT run_id FROM hyperv_operations WHERE id = $1)`, sent)
	h.status(h.dev, `[]`, `[]`, 0)
	if h.state(sent) != "not_started" {
		t.Errorf("a sent record: %s", h.state(sent))
	}
}

// A host with a long history cuts every answer. A cut answer decides nothing about a record it does not list: the record
// is asked for by ID, and the host naming the ID as missing is as good as a whole answer.
func TestHyperVSafetyCutReadMissing(t *testing.T) {
	h := hvFixtureNew(t)
	refuse := func(vm, code string) uuid.UUID {
		id := uuid.New()
		r := h.mustOp(h.tech, id, vm, "")
		h.complete(h.dev, r.RunID, hvLine(false, "", `{"code":"`+code+`","message":"No."}`))
		return id
	}
	stored := func(id uuid.UUID) {
		h.asOwner(`UPDATE winmod_run_results SET error = '{"code":"folder_missing","message":"No folder."}'
			WHERE run_id = (SELECT run_id FROM hyperv_operations WHERE id = $1)`, id)
	}
	reread := func(id uuid.UUID) bool {
		return h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND reread`, id) == 1
	}
	alerts := func() int { return h.count(`SELECT count(*) FROM alerts`) }
	open := func(id uuid.UUID) int {
		return h.count(`SELECT count(*) FROM alerts WHERE kind = 'hyperv_operation_interrupted' AND subject = $1 AND status <> 'resolved'`, id.String())
	}

	stuck := refuse(vmA, "some_new_refusal")
	h.status(h.dev, `[]`, `[]`, 0)
	if h.state(stuck) != "unknown" || open(stuck) != 1 {
		t.Fatalf("with no entry: %s, %d open alerts", h.state(stuck), open(stuck))
	}
	stored(stuck)

	before := alerts()
	h.status(h.dev, `[]`, `[]`, 59)
	if h.state(stuck) != "unknown" || !reread(stuck) || alerts() != before {
		t.Errorf("a cut answer: %s, reread %v, %d new alerts", h.state(stuck), reread(stuck), alerts()-before)
	}
	// The watcher's next read names it.
	if err := h.hv.Tick(h.ctx); err != nil {
		t.Fatal(err)
	}
	if h.count(`SELECT count(*) FROM jobs WHERE winmod->>'action' = 'hyperv.op_status' AND params->>'opIds' = $1`, stuck.String()) != 1 {
		t.Error("the record was not asked for by ID")
	}
	h.status(h.dev, `[]`, `[]`, 59, stuck)
	if h.state(stuck) != "not_started" || open(stuck) != 0 {
		t.Errorf("a cut answer that names it missing: %s, %d open alerts", h.state(stuck), open(stuck))
	}

	// Sent, with an ended run: the entry may be what was cut, so it does not go unknown.
	sent := refuse(vmA, "some_new_refusal")
	before = alerts()
	h.status(h.dev, `[]`, `[]`, 59)
	if h.state(sent) != "sent" || !reread(sent) || alerts() != before {
		t.Errorf("a sent record and a cut answer: %s, reread %v", h.state(sent), reread(sent))
	}
	// Named missing with no refusal that says nothing started: unknown, and it is not asked for at every pass after.
	h.status(h.dev, `[]`, `[]`, 59, sent)
	if h.state(sent) != "unknown" || reread(sent) {
		t.Errorf("named missing: %s, reread %v", h.state(sent), reread(sent))
	}
	h.status(h.dev, `[]`, `[]`, 59)
	h.status(h.dev, `[]`, `[]`, 59, sent)
	if h.state(sent) != "unknown" || reread(sent) {
		t.Errorf("an unknown record answered by ID: %s, reread %v", h.state(sent), reread(sent))
	}
}

// The alert: critical when the VM runs nowhere, a warning otherwise.
func TestHyperVSafetyAlerts(t *testing.T) {
	h := hvFixtureNew(t)
	inv := func(state string) {
		h.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1`, h.dev)
		h.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', 'hyperv.inventory', '', now(), false, $2)`,
			h.dev, `{"total":1,"truncated":false,"vms":[{"id":"`+vmA+`","name":"guest-1","state":"`+state+`","clustered":false},{"id":"`+vmB+`","name":"guest-2","state":"running","clustered":false}]}`)
	}
	sev := func(op uuid.UUID) string {
		return h.str(`SELECT severity FROM alerts WHERE kind = 'hyperv_operation_interrupted' AND subject = $1 AND status <> 'resolved'`, op.String())
	}
	open := func(op uuid.UUID, vm string) {
		r := h.mustOp(h.tech, op, vm, "")
		h.complete(h.dev, r.RunID, hvLine(true, `{"opId":"`+op.String()+`","jobId":null,"state":"running","revision":1,"epoch":1,"alreadyStarted":false}`, ""))
	}
	entryOn := func(op uuid.UUID, vm, state string) string {
		return strings.Replace(entry(op, state, ""), vmA, vm, 1)
	}
	a, b := uuid.New(), uuid.New()
	open(a, vmA)
	open(b, vmB)
	// A change drops the module's snapshots, so the inventory is missing when the interruption is first seen: a warning.
	h.status(h.dev, "["+entry(a, "interrupted", "")+","+entryOn(b, vmB, "interrupted")+"]", `[]`, 0)
	if sev(a) != "warning" {
		t.Errorf("without an inventory: %s", sev(a))
	}
	// An inventory that says the VM is off makes it critical at the next pass; the VM that runs stays a warning.
	inv("off")
	if err := h.hv.Tick(h.ctx); err != nil {
		t.Fatal(err)
	}
	if sev(a) != "critical" {
		t.Errorf("a VM that runs nowhere: %s", sev(a))
	}
	if sev(b) != "warning" {
		t.Errorf("a VM that runs: %s", sev(b))
	}
	if h.state(a) != "interrupted" {
		t.Errorf("state %s", h.state(a))
	}
	// An interrupted operation keeps its hold past the stalled limit; only the ceiling lets it go.
	h.exec(`UPDATE hyperv_operations SET last_progress_at = now() - interval '10 hours', hold_started_at = now() - interval '10 hours'`)
	if _, err := h.hv.EvaluateHolds(h.ctx); err != nil {
		t.Fatal(err)
	}
	if h.count(`SELECT count(*) FROM hyperv_operations WHERE hold AND state = 'interrupted'`) != 2 {
		t.Error("an interrupted operation's hold lapsed by a stall")
	}
	// Resume is accepted: the alert resolves when the entry runs again.
	h.status(h.dev, "["+entry(a, "running", "")+","+entryOn(b, vmB, "interrupted")+"]", `[]`, 0)
	if h.count(`SELECT count(*) FROM alerts WHERE kind = 'hyperv_operation_interrupted' AND subject = $1 AND status <> 'resolved'`, a.String()) != 0 {
		t.Error("the alert stays open after the operation runs again")
	}
}

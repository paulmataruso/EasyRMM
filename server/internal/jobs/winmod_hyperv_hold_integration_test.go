//go:build integration

package jobs

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/blockers"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The reboot hold (plan section 1b.4): what it keeps back, for how long, and how a held run ends.

// open starts an operation and has its start result recorded, so that the record is running.
func (h *hvFixture) running(vm string) uuid.UUID {
	h.t.Helper()
	op := uuid.New()
	r := h.mustOp(h.tech, op, vm, "")
	h.complete(h.dev, r.RunID, hvLine(true, `{"opId":"`+op.String()+`","jobId":null,"state":"running","revision":1,"epoch":1,"alreadyStarted":false}`, ""))
	if h.state(op) != "running" {
		h.t.Fatalf("state %s", h.state(op))
	}
	return op
}

func (h *hvFixture) poll() []string {
	h.t.Helper()
	resp, err := h.svc.Poll(h.ctx, h.dev, []string{agentproto.CapJobPwsh, agentproto.CapJobParams})
	if err != nil {
		h.t.Fatal(err)
	}
	var runs []string
	for _, j := range resp.Jobs {
		p, err := agentproto.VerifyJob(h.key, j, h.dev.String(), time.Now())
		if err != nil {
			h.t.Fatal(err)
		}
		runs = append(runs, p.RunID)
	}
	return runs
}

func (h *hvFixture) restart() *Job {
	h.t.Helper()
	j, err := h.svc.CreateMaintenanceJob(h.ctx, h.tech, MaintenanceInput{DeviceIDs: []uuid.UUID{h.dev}, Platform: "windows", Maintenance: Maintenance{Action: MaintRestart}})
	if err != nil {
		h.t.Fatal(err)
	}
	return j
}

func (h *hvFixture) runHeld(run uuid.UUID) string {
	h.t.Helper()
	r, err := h.svc.GetRun(h.ctx, h.admin, run)
	if err != nil {
		h.t.Fatal(err)
	}
	return r.Held
}

// A held restart is kept in the queue while a record is open, whatever its state; when the hold ends it does not go by
// itself: it waits for Run now.
func TestHyperVSafetyHeldRestartNeverRunsLate(t *testing.T) {
	h := hvFixtureNew(t)
	for _, state := range []string{"recorded", "sent", "running", "interrupted", "adopted", "unknown"} {
		h.exec(`DELETE FROM hyperv_operations`)
		op := uuid.New()
		h.exec(`INSERT INTO hyperv_operations (id, organization_id, site_id, device_id, kind, action, state, host_name) VALUES ($1, $2, $3, $4, 'write', 'hyperv.t_op', $5, 'HV-HOST')`,
			op, h.acme, h.hq, h.dev, state)
		j := h.restart()
		if runs := h.poll(); len(runs) != 0 {
			t.Errorf("a restart was delivered with an operation in state %s", state)
		}
		h.exec(`DELETE FROM job_runs WHERE job_id = $1`, j.ID)
	}
	h.exec(`DELETE FROM hyperv_operations`)

	op := h.running(vmA)
	j := h.restart()
	run := j.Runs[0].ID
	if got := h.poll(); len(got) != 0 {
		t.Fatalf("held restart delivered: %v", got)
	}
	if got := h.runHeld(run); got != HeldHyperVConfirm {
		t.Errorf("a one-off restart that was kept back: %q", got)
	}
	// The operation ends. The restart does not fire by itself.
	h.status(h.dev, "["+entry(op, "succeeded", "")+"]", `[]`, 0)
	if h.state(op) != "succeeded" {
		t.Fatalf("state %s", h.state(op))
	}
	if got := h.poll(); len(got) != 0 {
		t.Errorf("a held one-off restart ran late: %v", got)
	}
	// Run now needs job.manage; a Technician has it; the run then goes.
	if err := h.svc.RunNow(h.ctx, h.tech, run); err != nil {
		t.Fatal(err)
	}
	if got := h.poll(); len(got) != 1 || got[0] != run.String() {
		t.Errorf("after Run now: %v", got)
	}
	if err := h.svc.RunNow(h.ctx, h.tech, run); err == nil {
		t.Error("a run that is not waiting was confirmed")
	}
}

// What is held: a restart, a held service, a software run and a script whose text restarts or stops one; what is not.
func TestHyperVSafetyWhatIsHeld(t *testing.T) {
	h := hvFixtureNew(t)
	super := h.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	held := func(id uuid.UUID) bool {
		return h.count(`SELECT count(*) FROM jobs WHERE id = $1 AND hv_held`, id) == 1
	}
	maint := func(m Maintenance) uuid.UUID {
		j, err := h.svc.CreateMaintenanceJob(h.ctx, h.tech, MaintenanceInput{DeviceIDs: []uuid.UUID{h.dev}, Platform: "windows", Maintenance: m})
		if err != nil {
			t.Fatal(err)
		}
		return j.ID
	}
	for name, m := range map[string]Maintenance{"restart": {Action: MaintRestart}, "shutdown": {Action: MaintShutdown},
		"stop vmms": {Action: MaintServiceStop, Service: "vmms"}, "restart BITS": {Action: MaintServiceRestart, Service: "BITS"},
		"restart clussvc": {Action: MaintServiceRestart, Service: "ClusSvc"}} {
		if !held(maint(m)) {
			t.Errorf("%s is not held", name)
		}
	}
	for name, m := range map[string]Maintenance{"start vmms": {Action: MaintServiceStart, Service: "vmms"}, "restart spooler": {Action: MaintServiceRestart, Service: "Spooler"}} {
		if held(maint(m)) {
			t.Errorf("%s is held", name)
		}
	}
	sw, err := h.svc.CreateSoftwareJob(h.ctx, h.tech, SoftwareInput{DeviceIDs: []uuid.UUID{h.dev}, Software: Software{Action: ActionInstall, Manager: ManagerChocolatey, Package: "7zip"}})
	if err != nil || !held(sw.ID) {
		t.Errorf("a software run is not held: %v", err)
	}
	script := func(body string) uuid.UUID {
		sc, err := h.svc.CreateScript(h.ctx, super, ScriptInput{Name: "s" + uuid.NewString()[:6], Shell: "powershell", Body: body})
		if err != nil {
			t.Fatal(err)
		}
		j, err := h.svc.CreateJob(h.ctx, super, JobInput{ScriptID: sc.ID, DeviceIDs: []uuid.UUID{h.dev}})
		if err != nil {
			t.Fatal(err)
		}
		return j.ID
	}
	if !held(script("Stop-Service vmms\n")) || !held(script("shutdown.exe /r /t 0\n")) {
		t.Error("a script that restarts or stops a Hyper-V service is not held")
	}
	if held(script("Get-Service vmms\n")) {
		t.Error("a script that only reads a service is held")
	}
}

// claim never puts a held kind and an operation run in the same answer; a held run does not block the others.
func TestHyperVSafetyClaimNeverMixes(t *testing.T) {
	h := hvFixtureNew(t)
	// Neither holds yet: a restart, then an operation that holds nothing.
	h.restart()
	r, err := h.svc.RunWinmod(h.ctx, h.tech, WinmodInput{DeviceID: h.dev, Action: "hyperv.t_nohold", Confirm: "hyperv.t_nohold:guest-1",
		Params: json.RawMessage(fmt.Sprintf(`{"opId":%q,"vmId":%q,"vmName":"guest-1"}`, uuid.New(), vmA))})
	if err != nil {
		t.Fatal(err)
	}
	first := h.poll()
	if len(first) != 1 {
		t.Fatalf("a restart and an operation run in one answer: %v", first)
	}
	// The other goes with the next answer; here the first is only delivered, so the run that was not chosen stays queued.
	_ = r
	if h.count(`SELECT count(*) FROM job_runs WHERE status = 'queued'`) != 1 {
		t.Error("the run that was not chosen is not queued")
	}
}

func TestHyperVSafetyHeldRunDoesNotBlockOthers(t *testing.T) {
	h := hvFixtureNew(t)
	h.running(vmA)
	held := h.restart()
	if got := h.poll(); len(got) != 0 {
		t.Fatal(got)
	}
	// Queued after a held restart, a service start (not a held kind) goes at once: a held run blocks nobody.
	j, err := h.svc.CreateMaintenanceJob(h.ctx, h.tech, MaintenanceInput{DeviceIDs: []uuid.UUID{h.dev}, Platform: "windows", Maintenance: Maintenance{Action: MaintServiceStart, Service: "Spooler"}})
	if err != nil {
		t.Fatal(err)
	}
	if got := h.poll(); len(got) != 1 || got[0] != j.Runs[0].ID.String() {
		t.Errorf("a service start behind a held restart: %v", got)
	}
	_ = held
}

// A held run of a scheduled task's window expires at the window's end, held_past_window, and its owner is told; one the
// window outlasts goes by itself when the hold ends.
func TestHyperVSafetyWindowedHeldRun(t *testing.T) {
	h := hvFixtureNew(t)
	op := h.running(vmA)
	end := time.Now().Add(time.Hour)
	j, err := h.svc.CreateMaintenanceJob(h.ctx, h.tech, MaintenanceInput{DeviceIDs: []uuid.UUID{h.dev}, Platform: "windows", Maintenance: Maintenance{Action: MaintRestart}, HeldWindowEnd: end})
	if err != nil {
		t.Fatal(err)
	}
	run := j.Runs[0].ID
	if h.count(`SELECT count(*) FROM job_runs WHERE id = $1 AND held_window AND expires_at <= $2::timestamptz + interval '1 second'`, run, end) != 1 {
		t.Error("a held kind of a window does not expire at the window's end")
	}
	if got := h.poll(); len(got) != 0 {
		t.Fatal("delivered under a hold")
	}
	if got := h.runHeld(run); got != HeldHyperV {
		t.Errorf("a windowed run under a hold: %q", got)
	}
	// The hold ends inside the window: it goes by itself.
	h.status(h.dev, "["+entry(op, "succeeded", "")+"]", `[]`, 0)
	if got := h.poll(); len(got) != 1 {
		t.Errorf("a windowed run after the hold: %v", got)
	}

	// A second one is still held when the window ends.
	h.exec(`DELETE FROM job_runs WHERE job_id = $1`, j.ID)
	h.running(vmB)
	j2, err := h.svc.CreateMaintenanceJob(h.ctx, h.tech, MaintenanceInput{DeviceIDs: []uuid.UUID{h.dev}, Platform: "windows", Maintenance: Maintenance{Action: MaintShutdown}, HeldWindowEnd: end})
	if err != nil {
		t.Fatal(err)
	}
	if got := h.poll(); len(got) != 0 {
		t.Fatal("delivered under a hold")
	}
	h.exec(`UPDATE job_runs SET expires_at = now() - interval '1 second' WHERE id = $1`, j2.Runs[0].ID)
	if _, err := h.svc.Sweep(h.ctx); err != nil {
		t.Fatal(err)
	}
	if got := h.str(`SELECT status || ': ' || error FROM job_runs WHERE id = $1`, j2.Runs[0].ID); !strings.Contains(got, "expired") || !strings.Contains(got, "held_past_window") {
		t.Errorf("the run: %s", got)
	}
	if h.count(`SELECT count(*) FROM alerts WHERE kind = 'hyperv_held_run' AND subject = $1`, j2.Runs[0].ID.String()) != 1 ||
		h.count(`SELECT count(*) FROM audit_log WHERE action = 'device.held_run_expired' AND target_id = $1`, j2.Runs[0].ID.String()) != 1 {
		t.Error("the owner and the device were not told")
	}
	// A one-off that expires while held says so too.
	j3 := h.restart()
	_ = h.poll()
	h.exec(`UPDATE job_runs SET expires_at = now() - interval '1 second' WHERE id = $1`, j3.Runs[0].ID)
	if _, err := h.svc.Sweep(h.ctx); err != nil {
		t.Fatal(err)
	}
	if got := h.str(`SELECT error FROM job_runs WHERE id = $1`, j3.Runs[0].ID); !strings.Contains(got, "nobody confirmed") {
		t.Errorf("a held one-off that expired: %s", got)
	}
}

// A run the computer's own check refused (exit code 3) ends failed with the plain reason, its owner is told, and it is not
// queued again.
func TestHyperVSafetyHostRefusal(t *testing.T) {
	h := hvFixtureNew(t)
	j := h.restart()
	run := j.Runs[0].ID
	if got := h.poll(); len(got) != 1 {
		t.Fatal(got)
	}
	if st, err := h.svc.Start(h.ctx, h.dev, run); err != nil || !st.Proceed {
		t.Fatal(st, err)
	}
	if err := h.svc.Result(h.ctx, h.dev, run, agentproto.ResultRequest{Status: StatusFailed, ExitCode: ptr(3)}); err != nil {
		t.Fatal(err)
	}
	if got := h.str(`SELECT status || ': ' || error FROM job_runs WHERE id = $1`, run); got != "failed: Held by a Hyper-V operation; not run." {
		t.Errorf("%s", got)
	}
	if h.count(`SELECT count(*) FROM alerts WHERE kind = 'hyperv_held_run' AND subject = $1`, run.String()) != 1 {
		t.Error("its owner was not told")
	}
	if got := h.poll(); len(got) != 0 {
		t.Error("the refused run was sent again")
	}
}

// The hold's lifetime: a progressing record never lapses before the ceiling; a stalled one lapses at the limit, with the
// warning an hour before; an interrupted, unknown or adopted one lapses only at the ceiling.
func TestHyperVSafetyHoldLifetime(t *testing.T) {
	h := hvFixtureNew(t)
	op := h.running(vmA)
	lapse := func() int {
		n, err := h.hv.EvaluateHolds(h.ctx)
		if err != nil {
			t.Fatal(err)
		}
		return n
	}
	held := func() bool { return h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND hold`, op) == 1 }
	age := func(hold, progress string) {
		h.exec(`UPDATE hyperv_operations SET hold_started_at = now() - $2::interval, last_progress_at = now() - $3::interval WHERE id = $1`, op, hold, progress)
	}
	alert := func(kind string) int {
		return h.count(`SELECT count(*) FROM alerts WHERE kind = $1 AND subject = $2 AND status <> 'resolved'`, kind, op.String())
	}

	// Progressing for six days: held, with the warning that it took long.
	age("6 days", "1 minute")
	if lapse() != 0 || !held() {
		t.Error("a progressing operation lapsed before the ceiling")
	}
	if alert("hyperv_hold_long") != 1 {
		t.Error("no hyperv_hold_long for an operation that outlasted the limit while progressing")
	}
	// An hour before a stalled lapse: the warning, and still held.
	age("9 hours", "7 hours 30 minutes")
	if lapse() != 0 || !held() || alert("hyperv_hold_expiring") != 1 {
		t.Errorf("an hour before the limit: held %v, expiring alerts %d", held(), alert("hyperv_hold_expiring"))
	}
	// At the limit: it lapses, the warning goes, and the record stays open.
	age("9 hours", "8 hours 1 minute")
	if lapse() != 1 || held() {
		t.Error("a stalled operation did not lapse at the limit")
	}
	if alert("hyperv_hold_expiring") != 0 || h.state(op) != "running" {
		t.Error("the warning stays, or the record closed with its hold")
	}
	// Progress brings the hold back (nobody released it).
	h.status(h.dev, "["+entry(op, "running", "")+"]", `[]`, 0)
	if !held() {
		t.Error("progress did not bring the hold back")
	}
	// Interrupted: only the ceiling.
	h.status(h.dev, "["+entry(op, "interrupted", "")+"]", `[]`, 0)
	age("3 days", "3 days")
	if lapse() != 0 || !held() {
		t.Error("an interrupted operation lapsed by a stall")
	}
	age("7 days 1 minute", "1 minute")
	if lapse() != 1 || held() {
		t.Error("the ceiling did not lapse the hold")
	}
	// A person's release is not undone by progress.
	other := h.running(vmB)
	h.exec(`UPDATE hyperv_operations SET hold = false, hold_released_by = 'admin@example.com' WHERE id = $1`, other)
	h.status(h.dev, "["+entry(other, "running", "")+"]", `[]`, 0)
	if h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND hold`, other) != 0 {
		t.Error("progress took back a hold a person released")
	}
}

// hold_release, op_resume, op_rollback, op_close: step-up and the typed confirmation where the tier says, the epoch, and
// what each does to the record.
func TestHyperVSafetyControlActions(t *testing.T) {
	h := hvFixtureNew(t)
	op := h.running(vmA)
	h.status(h.dev, "["+entry(op, "interrupted", "")+"]", `[]`, 0)
	if h.state(op) != "interrupted" {
		t.Fatal(h.state(op))
	}
	run := func(c access.Caller, action, params, confirm string) (*WinmodRun, error) {
		return h.svc.RunWinmod(h.ctx, c, WinmodInput{DeviceID: h.dev, Action: action, Params: json.RawMessage(params), Confirm: confirm})
	}
	p := func(extra string) string {
		return fmt.Sprintf(`{"opId":%q,"vmName":"guest-1"%s}`, op, extra)
	}
	jobsBefore := func() int { return h.count(`SELECT count(*) FROM jobs`) }

	// Epoch: a stale one is refused before a job exists.
	n := jobsBefore()
	if _, err := run(h.tech, "hyperv.op_resume", p(`,"epoch":7`), "hyperv.op_resume:guest-1"); codeOf(t, err) != "stale_request" {
		t.Errorf("a stale resume: %v", err)
	}
	if jobsBefore() != n {
		t.Error("a stale resume left a job")
	}
	// The VM's name is typed.
	if _, err := run(h.tech, "hyperv.op_resume", p(`,"epoch":1`), "hyperv.op_resume:other"); err == nil {
		t.Error("a resume with the wrong name")
	}
	// A record that is not interrupted cannot be resumed or rolled back.
	other := h.running(vmB)
	if _, err := run(h.tech, "hyperv.op_resume", fmt.Sprintf(`{"opId":%q,"vmName":"guest-1","epoch":1}`, other), "hyperv.op_resume:guest-1"); codeOf(t, err) != "not_interrupted" {
		t.Errorf("a running operation: %v", err)
	}
	// Resume: accepted; when the host answers, the record runs again at the host's epoch.
	res, err := run(h.tech, "hyperv.op_resume", p(`,"epoch":1`), "hyperv.op_resume:guest-1")
	if err != nil {
		t.Fatal(err)
	}
	h.complete(h.dev, res.RunID, hvLine(true, fmt.Sprintf(`{"opId":%q,"epoch":2,"state":"running","step":"apply"}`, op), ""))
	if h.state(op) != "running" || h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND epoch = 2 AND hold`, op) != 1 {
		t.Errorf("after resume: %s", h.state(op))
	}
	// A second resume with the old epoch is a duplicate: refused.
	if _, err := run(h.tech, "hyperv.op_resume", p(`,"epoch":1`), "hyperv.op_resume:guest-1"); err == nil {
		t.Error("a duplicate resume was accepted")
	}

	// Roll back: tier 3. It needs a step-up, and the list of registered VMs is sent with it.
	h.status(h.dev, "["+strings.Replace(entry(op, "interrupted", ""), `"epoch":1`, `"epoch":2`, 1)+"]", `[]`, 0)
	h.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', 'hyperv.inventory', '', now(), false, $2)`,
		h.dev, `{"total":2,"truncated":false,"vms":[{"id":"`+vmB+`","name":"b","state":"running"},{"id":"`+vmA+`","name":"a","state":"off"}]}`)
	h.svc.SetStepUp(stepUpStub{err: errors.New("too old")})
	n = jobsBefore()
	if _, err := run(h.admin, "hyperv.op_rollback", p(`,"epoch":2`), "hyperv.op_rollback:guest-1"); err == nil {
		t.Error("a rollback without a step-up")
	}
	if jobsBefore() != n {
		t.Error("a rollback without a step-up left a job")
	}
	h.svc.SetStepUp(stepUpStub{})
	rb, err := run(h.admin, "hyperv.op_rollback", p(`,"epoch":2`), "hyperv.op_rollback:guest-1")
	if err != nil {
		t.Fatal(err)
	}
	job := h.str(`SELECT params::text FROM jobs WHERE id = $1`, rb.JobID)
	var params map[string]any
	_ = json.Unmarshal([]byte(job), &params)
	if got := jsonOf(params["_registeredVmIds"]); got != `"1111111122222222"` {
		t.Errorf("the list of registered VMs: %s", got)
	}
	// A host whose inventory is older than a day makes a deleting rollback refuse (it cannot be sure).
	h.exec(`UPDATE windows_module_snapshots SET taken_at = now() - interval '25 hours' WHERE action = 'hyperv.inventory'`)
	if _, err := run(h.admin, "hyperv.op_rollback", p(`,"epoch":2`), "hyperv.op_rollback:guest-1"); codeOf(t, err) != "peer_inventory_stale" {
		t.Errorf("a stale inventory: %v", err)
	}

	// Close: not while it is open and progressing.
	prog := h.running("33333333-3333-4333-8333-333333333333")
	if _, err := run(h.admin, "hyperv.op_close", fmt.Sprintf(`{"opId":%q,"vmName":"guest-1","epoch":1}`, prog), "hyperv.op_close:guest-1"); codeOf(t, err) != "not_closable" {
		t.Errorf("closing a running operation: %v", err)
	}
	// An interrupted one: step-up and the typed name; the answer releases the hold and the lock.
	h.status(h.dev, "["+strings.Replace(entry(op, "interrupted", ""), `"epoch":1`, `"epoch":2`, 1)+"]", `[]`, 0)
	cl, err := run(h.admin, "hyperv.op_close", p(`,"epoch":2`), "hyperv.op_close:guest-1")
	if err != nil {
		t.Fatal(err)
	}
	h.complete(h.dev, cl.RunID, hvLine(true, fmt.Sprintf(`{"opId":%q,"epoch":3,"state":"abandoned","entry":"closed","holdDeleted":true}`, op), ""))
	if h.state(op) != "abandoned" || h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND NOT hold AND settled_at IS NOT NULL`, op) != 1 {
		t.Errorf("after close: %s", h.state(op))
	}
	if h.count(`SELECT count(*) FROM alerts WHERE subject = $1 AND status <> 'resolved'`, op.String()) != 0 {
		t.Error("the alert stays after the close")
	}
	// The lock is released: the VM can be used again.
	if _, err := h.op(h.tech, uuid.New(), vmA, ""); err != nil {
		t.Errorf("after the close: %v", err)
	}
}

// hold_release: step-up and the computer's name; the server's hold goes in the request's own transaction.
func TestHyperVSafetyHoldRelease(t *testing.T) {
	h := hvFixtureNew(t)
	op := h.running(vmA)
	p := fmt.Sprintf(`{"opId":%q,"computerName":"HV-HOST"}`, op)
	if _, err := h.svc.RunWinmod(h.ctx, h.admin, WinmodInput{DeviceID: h.dev, Action: "hyperv.hold_release", Params: json.RawMessage(p), Confirm: "hyperv.hold_release:other"}); err == nil {
		t.Error("released with the wrong name")
	}
	h.svc.SetStepUp(stepUpStub{err: errors.New("too old")})
	if _, err := h.svc.RunWinmod(h.ctx, h.admin, WinmodInput{DeviceID: h.dev, Action: "hyperv.hold_release", Params: json.RawMessage(p), Confirm: "hyperv.hold_release:HV-HOST"}); err == nil {
		t.Error("released without a step-up")
	}
	if h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND hold`, op) != 1 {
		t.Error("a refused release changed the hold")
	}
	h.svc.SetStepUp(stepUpStub{})
	if _, err := h.svc.RunWinmod(h.ctx, h.admin, WinmodInput{DeviceID: h.dev, Action: "hyperv.hold_release", Params: json.RawMessage(p), Confirm: "hyperv.hold_release:HV-HOST"}); err != nil {
		t.Fatal(err)
	}
	if h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND NOT hold AND hold_released_by = 'admin@example.com' AND state = 'running'`, op) != 1 {
		t.Error("the hold was not released")
	}
	if h.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.hold_released' AND target_id = $1`, op.String()) != 1 {
		t.Error("the release is not audited")
	}
	// A restart now goes (a released hold is no hold), once the person confirms it, since it was held.
	j := h.restart()
	delivered := false
	for _, r := range h.poll() {
		delivered = delivered || r == j.Runs[0].ID.String()
	}
	if !delivered {
		t.Error("a restart after the release was not sent")
	}
}

// job_cancel: tier 2 for a job a record of this computer names; tier 3, with a step-up, for any other.
func TestHyperVSafetyJobCancelTier(t *testing.T) {
	h := hvFixtureNew(t)
	op := h.running(vmA)
	h.exec(`UPDATE hyperv_operations SET winmod_job_ids = ARRAY['Microsoft:AAAA'] WHERE id = $1`, op)
	cancel := func(job string) error {
		_, err := h.svc.RunWinmod(h.ctx, h.tech, WinmodInput{DeviceID: h.dev, Action: "hyperv.job_cancel", Params: json.RawMessage(fmt.Sprintf(`{"jobId":%q}`, job)), Confirm: "hyperv.job_cancel:" + job})
		return err
	}
	h.svc.SetStepUp(stepUpStub{err: errors.New("too old")})
	if err := cancel("Microsoft:AAAA"); err != nil {
		t.Errorf("a job a record names needs no step-up: %v", err)
	}
	if err := cancel("Microsoft:BBBB"); err == nil {
		t.Error("another job was canceled without a step-up")
	}
	h.svc.SetStepUp(stepUpStub{})
	if err := cancel("Microsoft:BBBB"); err != nil {
		t.Errorf("another job with a step-up: %v", err)
	}
}

// Closing a record whose host is away, and the housekeeping close at its next contact.
func TestHyperVSafetyCloseOffline(t *testing.T) {
	h := hvFixtureNew(t)
	op := h.running(vmA)
	h.status(h.dev, "["+entry(op, "interrupted", "")+"]", `[]`, 0)
	step := func() error { return nil }
	// The host answers: use the normal close.
	if _, err := h.hv.CloseOffline(h.ctx, h.admin, op, "hyperv.op_close:guest-1", 1, step); codeOf(t, err) != "host_online" {
		t.Errorf("an online host: %v", err)
	}
	h.exec(`UPDATE devices SET agent_last_seen_at = now() - interval '1 hour' WHERE id = $1`, h.dev)
	for name, f := range map[string]func() error{
		"the wrong name": func() error {
			_, err := h.hv.CloseOffline(h.ctx, h.admin, op, "hyperv.op_close:other", 1, step)
			return err
		},
		"a stale epoch": func() error {
			_, err := h.hv.CloseOffline(h.ctx, h.admin, op, "hyperv.op_close:guest-1", 9, step)
			return err
		},
		"no step-up": func() error {
			_, err := h.hv.CloseOffline(h.ctx, h.admin, op, "hyperv.op_close:guest-1", 1, func() error { return errors.New("too old") })
			return err
		},
		"a technician": func() error {
			_, err := h.hv.CloseOffline(h.ctx, h.tech, op, "hyperv.op_close:guest-1", 1, step)
			return err
		},
	} {
		if f() == nil {
			t.Errorf("closed with %s", name)
		}
	}
	if h.state(op) != "interrupted" {
		t.Fatal("a refused close changed the record")
	}
	if _, err := h.hv.CloseOffline(h.ctx, h.admin, op, "hyperv.op_close:guest-1", 1, step); err != nil {
		t.Fatal(err)
	}
	if h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND state = 'abandoned' AND close_pending AND NOT hold`, op) != 1 {
		t.Fatal("the record is not closed alone")
	}
	// The host comes back and is read: the entry is open at epoch 4; the server sends the housekeeping close by itself.
	h.exec(`UPDATE devices SET agent_last_seen_at = now() WHERE id = $1`, h.dev)
	h.status(h.dev, "["+strings.Replace(entry(op, "interrupted", ""), `"epoch":1`, `"epoch":4`, 1)+"]", `[]`, 0)
	if h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND epoch = 4`, op) != 1 {
		t.Fatal("the entry's epoch was not kept for the close")
	}
	if err := h.hv.Tick(h.ctx); err != nil {
		t.Fatal(err)
	}
	p := h.str(`SELECT j.params::text FROM jobs j WHERE j.winmod->>'action' = 'hyperv.op_close' ORDER BY j.created_at DESC LIMIT 1`)
	var params map[string]any
	_ = json.Unmarshal([]byte(p), &params)
	if params["opId"] != op.String() || params["housekeeping"] != true || fmt.Sprint(params["epoch"]) != "4" {
		t.Errorf("the housekeeping close: %v", params)
	}
	// Once the host marked it, nothing is pending, and it is sent only once.
	n := h.count(`SELECT count(*) FROM jobs WHERE winmod->>'action' = 'hyperv.op_close'`)
	if err := h.hv.Tick(h.ctx); err != nil {
		t.Fatal(err)
	}
	if h.count(`SELECT count(*) FROM jobs WHERE winmod->>'action' = 'hyperv.op_close'`) != n {
		t.Error("the housekeeping close was sent twice")
	}
}

// A deleting action receives the VM IDs of every Hyper-V host of the organization, and is refused when one host's
// inventory is old, cut or missing.
func TestHyperVSafetyRegisteredVMs(t *testing.T) {
	h := hvFixtureNew(t)
	second := h.winmodDevice("HV-HOST-2", "windows")
	snap := func(dev uuid.UUID, ago, body string) {
		h.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1`, dev)
		h.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', 'hyperv.inventory', '', now() - $2::interval, false, $3)`, dev, ago, body)
	}
	del := func() (*WinmodRun, error) {
		return h.svc.RunWinmod(h.ctx, h.admin, WinmodInput{DeviceID: h.dev, Action: "hyperv.t_delete", Params: json.RawMessage(`{"vmName":"x"}`), Confirm: "hyperv.t_delete:x"})
	}
	snap(h.dev, "1 hour", `{"total":1,"truncated":false,"vms":[{"id":"`+vmB+`","name":"b","state":"off"}]}`)
	snap(second, "1 hour", `{"total":2,"truncated":false,"vms":[{"id":"`+vmA+`","name":"a","state":"off"},{"id":"`+vmB+`","name":"b","state":"off"}]}`)
	run, err := del()
	if err != nil {
		t.Fatal(err)
	}
	if got := jsonOf(h.jobParams(run.JobID)["_registeredVmIds"]); got != `"1111111122222222"` {
		t.Errorf("the union of the hosts' VMs, sorted and without duplicates: %s", got)
	}
	snap(second, "26 hours", `{"total":1,"truncated":false,"vms":[]}`)
	if _, err := del(); codeOf(t, err) != "peer_inventory_stale" {
		t.Errorf("an old inventory: %v", err)
	}
	snap(second, "1 hour", `{"total":9,"truncated":true,"vms":[]}`)
	if _, err := del(); codeOf(t, err) != "peer_inventory_stale" {
		t.Errorf("a cut inventory: %v", err)
	}
	h.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1`, second)
	h.exec(`UPDATE devices SET roles = '[{"name":"hyperv","state":"present"}]' WHERE id = $1`, second)
	if _, err := del(); codeOf(t, err) != "peer_inventory_stale" {
		t.Errorf("a host that was never read: %v", err)
	}
}

// The blockers of a retire or an organization move are the open records of the computer.
func TestHyperVSafetyBlockers(t *testing.T) {
	h := hvFixtureNew(t)
	check := func() error {
		return h.db.ReadTx(h.ctx, database.System, func(tx pgx.Tx) error { return blockers.CheckBlockers(h.ctx, tx, h.dev, "HV-HOST") })
	}
	if err := check(); err != nil {
		t.Fatalf("nothing open: %v", err)
	}
	h.running(vmA)
	if err := check(); codeOf(t, err) != "hyperv_operation_open" {
		t.Errorf("an open operation does not block: %v", err)
	}
	h.exec(`UPDATE hyperv_operations SET state = 'abandoned', settled_at = now(), hold = false`)
	if err := check(); err != nil {
		t.Errorf("a closed operation blocks: %v", err)
	}
}

// A close the host answers with "this entry has ended" (a failed import, for one) is not a close: the record is read again and
// settles as the journal's own end state, whatever it was open as, and it holds nothing afterwards.
func TestHyperVSafetyCloseOfAnEndedEntry(t *testing.T) {
	h := hvFixtureNew(t)
	op := h.running(vmA)
	h.status(h.dev, "["+entry(op, "interrupted", "")+"]", `[]`, 0)
	cl, err := h.svc.RunWinmod(h.ctx, h.admin, WinmodInput{DeviceID: h.dev, Action: "hyperv.op_close", Params: json.RawMessage(fmt.Sprintf(`{"opId":%q,"vmName":"guest-1","epoch":1}`, op)), Confirm: "hyperv.op_close:guest-1"})
	if err != nil {
		t.Fatal(err)
	}
	// the host's entry had already failed: it answers with that state and closes nothing
	h.complete(h.dev, cl.RunID, hvLine(true, fmt.Sprintf(`{"opId":%q,"epoch":1,"state":"failed","entry":"ended","holdDeleted":false}`, op), ""))
	if h.state(op) == "abandoned" {
		t.Fatal("an entry the host had already ended was recorded as closed by a person")
	}
	if h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND reread`, op) != 1 {
		t.Error("the record is not read again")
	}
	h.status(h.dev, "["+entry(op, "failed", "")+"]", `[]`, 0)
	if h.state(op) != "failed" || h.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND NOT hold AND settled_at IS NOT NULL`, op) != 1 {
		t.Errorf("after the read: %s", h.state(op))
	}
}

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
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	hvmod "github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv"
)

// The pairs of ADR-0115 section 1.2 through the real winmod path, the real operations actions (op_status, op_pair_end, the leftovers) and a
// real PostgreSQL. The two halves are stand-ins with the framework's shapes (a receive and a send bound on vmId and path): the real move
// actions are W3-3a's. A is the source (HQ), B the destination (Branch).

const pairPath = `D:\VMs\guest-1`

type pairFixture struct {
	*hvFixture
	a, b      uuid.UUID
	siteAdmin access.Caller // Site Administrator of HQ only: A's site, not B's
	cat       *winmod.Catalog
}

func pairActions() []winmod.Action {
	half := func(name, kind, partner, role string) winmod.Action {
		return hvAction(name, func(a *winmod.Action) {
			a.Operation, a.Destructive, a.Subject, a.Permission = kind, true, "vmName", rbac.PermHyperVManage
			a.Params = append(a.Params,
				winmod.Param{Name: "vmId", Type: winmod.GUID, Required: true}, winmod.Param{Name: "vmName", Type: winmod.Name, Required: true},
				winmod.Param{Name: "path", Type: winmod.Text, Required: true, Max: 260},
				winmod.Param{Name: winmod.ParamPairOpID, Type: winmod.GUID, Required: true}, winmod.Param{Name: winmod.ParamPeerDeviceID, Type: winmod.GUID, Required: true})
			a.Pair = &winmod.PairSpec{Role: role, Partner: partner, Bind: []string{"vmId", "path"}}
		})
	}
	return []winmod.Action{
		// Another operation on a VM (hvFixture.op).
		hvAction("hyperv.t_op", func(a *winmod.Action) {
			a.Operation, a.Confirm, a.Subject = "write", true, "vmName"
			a.Params = append(a.Params, vmParams()...)
		}),
		half("hyperv.t_receive", "migrate_receive", "migrate_send", winmod.PairReceive),
		half("hyperv.t_send", "migrate_send", "migrate_receive", winmod.PairSend),
	}
}

func pairFixtureNew(t *testing.T) *pairFixture {
	t.Helper()
	f := newFixture(t)
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: key})
	if err != nil {
		t.Fatal(err)
	}
	cat, err := winmod.NewCatalog(append(hvmod.Actions(), pairActions()...)...)
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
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
	h.dev = f.winmodDevice("HV-A", "windows")
	h.setVersion(h.dev, hvAgent)
	h.admin = f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	h.tech = f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	p := &pairFixture{hvFixture: h, a: h.dev, cat: cat}
	p.b = f.device(f.branch, "HV-B", "windows")
	if _, err := f.svc.Poll(f.ctx, p.b, nil); err != nil {
		t.Fatal(err)
	}
	h.setVersion(p.b, hvAgent)
	p.siteAdmin = f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	// Both hosts were read as Hyper-V hosts, an hour ago: A with the VM, B without.
	p.inventory(p.a, "1 hour", true, true)
	p.inventory(p.b, "1 hour", false, false)
	return p
}

// joinChanges puts the device-change gate in front, as app.go does: a request meets it before Hyper-V's own rules
// (at job creation, and again in checkStart for each host), so the codes they give are not reached while it refuses.
func (p *pairFixture) joinChanges() {
	join := changeJoin{hv: p.hv, cat: p.cat}
	p.svc.SetChangeHook(join)
	p.hv.SetChangeGate(join.Gate)
}

// changeJoin stands in for changes.Service, which imports this package, as app.go joins it with Hyper-V's operation
// records (hyperv/changejoin.go): its Gate refuses every operation action (app.go registers them all as writes) while
// the real hyperv.ChangeBlocker refuses for an open operation. There is no armed change in these tests.
type changeJoin struct {
	hv  *hyperv.Service
	cat *winmod.Catalog
}

func (j changeJoin) Gate(ctx context.Context, tx pgx.Tx, device uuid.UUID, kind, action string) error {
	if a, ok := j.cat.Lookup(action); kind != KindWinmod || !ok || a.Operation == "" {
		return nil
	}
	return j.hv.ChangeBlocker(ctx, tx, device)
}

func (changeJoin) Open(context.Context, pgx.Tx, access.Caller, uuid.UUID, ChangeRef) error {
	return errors.New("no change is opened in the pair tests")
}

// inventory stores a host's whole inventory, taken that long ago, with or without the VM (running or off).
func (p *pairFixture) inventory(dev uuid.UUID, ago string, listed, running bool) {
	p.t.Helper()
	vms := ""
	if listed {
		state := "off"
		if running {
			state = "running"
		}
		vms = fmt.Sprintf(`{"id":%q,"name":"guest-1","state":%q}`, vmA, state)
	}
	p.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.inventory'`, dev)
	p.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data) VALUES ($1, 'hyperv', 'hyperv.inventory', '', now() - $2::interval, false, $3)`,
		dev, ago, fmt.Sprintf(`{"total":1,"truncated":false,"vms":[%s]}`, vms))
}

func (p *pairFixture) half(who access.Caller, dev uuid.UUID, action string, op, pair, peer uuid.UUID, vm, path string) (*WinmodRun, error) {
	params := map[string]any{"opId": op.String(), "vmId": vm, "vmName": "guest-1", "path": path, "pairOpId": pair.String(), "peerDeviceId": peer.String()}
	return p.svc.RunWinmod(p.ctx, who, WinmodInput{DeviceID: dev, Action: action, Params: json.RawMessage(jsonOf(params)), Confirm: action + ":guest-1"})
}

func (p *pairFixture) receive(who access.Caller, recv, send uuid.UUID) (*WinmodRun, error) {
	return p.half(who, p.b, "hyperv.t_receive", recv, send, p.a, vmA, pairPath)
}

func (p *pairFixture) send(who access.Caller, send, recv uuid.UUID) (*WinmodRun, error) {
	return p.half(who, p.a, "hyperv.t_send", send, recv, p.b, vmA, pairPath)
}

// started has the host answer the starting script: the operation runs.
func (p *pairFixture) started(dev uuid.UUID, run *WinmodRun, op uuid.UUID) {
	p.t.Helper()
	p.complete(dev, run.RunID, hvLine(true, fmt.Sprintf(`{"opId":%q,"state":"running","epoch":1}`, op), ""))
}

// pairEntry is a half's journal entry: at the await step (or the step before it) for a receive, the move step for a send.
func pairEntry(op uuid.UUID, kind, state, steps string) string {
	return fmt.Sprintf(`{"opId":%q,"kind":%q,"action":"hyperv.t_x","vmId":%q,"vmName":"guest-1","hostName":"HV","state":%q,"epoch":1,"revision":3,"percent":40,"steps":%s}`,
		op, kind, vmA, state, steps)
}

const (
	atFolder = `[{"name":"folder","state":"running"},{"name":"await","state":"pending","await":true}]`
	atAwait  = `[{"name":"folder","state":"done"},{"name":"await","state":"running","await":true,"progress":{"bytes":10,"total":100}}]`
	awaited  = `[{"name":"folder","state":"done"},{"name":"await","state":"done","await":true}]`
	moving   = `[{"name":"move","state":"running"}]`
)

// waiting makes a receive that runs at its await step and was just read.
func (p *pairFixture) waiting(recv, send uuid.UUID) {
	p.t.Helper()
	run, err := p.receive(p.admin, recv, send)
	if err != nil {
		p.t.Fatal(err)
	}
	p.started(p.b, run, recv)
	p.status(p.b, "["+pairEntry(recv, "migrate_receive", "running", atAwait)+"]", `[]`, 0)
}

func (p *pairFixture) detail(op uuid.UUID, key string) string {
	return p.str(`SELECT coalesce(detail->>$2, '') FROM hyperv_operations WHERE id = $1`, op, key)
}

// audited counts the audit rows of an action about the operation, by device.
func (p *pairFixture) audited(action string, op uuid.UUID, dev uuid.UUID) int {
	return p.count(`SELECT count(*) FROM audit_log WHERE action = $1 AND target_id = $2 AND device_id = $3`, action, op.String(), dev)
}

func (p *pairFixture) jobsOf(dev uuid.UUID, action string) int {
	return p.count(`SELECT count(*) FROM jobs j JOIN job_runs r ON r.job_id = j.id WHERE r.device_id = $1 AND j.winmod->>'action' = $2`, dev, action)
}

// The send binds only to its own receive, and only once that receive waits at its await step and was read in the last two minutes; a
// receive older than an hour is stale. Each refusal leaves no job and no record. A send does not count its own receive as a conflict;
// anything else open on the VM still refuses on either host. The other host's site needs the permission too.
func TestHyperVPairBinding(t *testing.T) {
	p := pairFixtureNew(t)
	recv, send := uuid.New(), uuid.New()
	refused := func(name string, err error, code string) {
		t.Helper()
		if err == nil {
			t.Errorf("%s: accepted", name)
			return
		}
		if e, ok := apperr.As(err); !ok || e.Code != code {
			t.Errorf("%s: %v, want %s", name, err, code)
		}
	}
	// A send first: no receive.
	_, err := p.send(p.admin, send, recv)
	refused("a send before its receive", err, hyperv.CodePairMismatch)

	// The receive needs hyperv.manage at B's site as well as A's.
	// (B is not visible to the site administrator of A at all; the technician lacks hyperv.manage.)
	if _, err = p.receive(p.siteAdmin, recv, send); err == nil {
		t.Error("a site administrator of A only started the receive on B")
	}
	if _, err = p.receive(p.tech, recv, send); err == nil {
		t.Error("a technician started a receive")
	}
	if p.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1`, recv) != 0 {
		t.Error("a refused receive left a record")
	}
	// A receive whose pairOpId names a record that exists.
	otherOp := uuid.New()
	p.mustOp(p.admin, otherOp, vmB, "")
	_, err = p.receive(p.admin, uuid.New(), otherOp)
	refused("a receive naming an existing record", err, hyperv.CodePairMismatch)

	run, err := p.receive(p.admin, recv, send)
	if err != nil {
		t.Fatal(err)
	}
	if p.detail(recv, "role") != "receive" || p.detail(recv, "pairOpId") != send.String() ||
		p.str(`SELECT detail->'bind'->>'path' FROM hyperv_operations WHERE id = $1`, recv) != strings.ToLower(pairPath) ||
		p.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND $2 = ANY (peer_device_ids) AND device_id = $3 AND hold`, recv, p.a, p.b) != 1 {
		t.Errorf("the receive's record: %s", p.str(`SELECT detail::text FROM hyperv_operations WHERE id = $1`, recv))
	}
	if p.audited("hyperv.operation_recorded", recv, p.a) != 1 || p.audited("hyperv.operation_recorded", recv, p.b) != 1 {
		t.Error("the receive is not audited on both hosts")
	}
	jobs := func() int { return p.count(`SELECT count(*) FROM jobs`) }

	// Recorded, then running with no read of its steps, then read at the step before the await: not ready.
	_, err = p.send(p.admin, send, recv)
	refused("a send to a recorded receive", err, hyperv.CodeReceiveNotReady)
	p.started(p.b, run, recv)
	_, err = p.send(p.admin, send, recv)
	refused("a send to a receive never read", err, hyperv.CodeReceiveNotReady)
	p.status(p.b, "["+pairEntry(recv, "migrate_receive", "running", atFolder)+"]", `[]`, 0)
	_, err = p.send(p.admin, send, recv)
	refused("a send to a receive still making its folder", err, hyperv.CodeReceiveNotReady)
	p.status(p.b, "["+pairEntry(recv, "migrate_receive", "running", atAwait)+"]", `[]`, 0)
	before := jobs()

	// What must match.
	_, err = p.half(p.admin, p.a, "hyperv.t_send", send, recv, p.b, vmA, `E:\Elsewhere`)
	refused("another path", err, hyperv.CodePairMismatch)
	_, err = p.half(p.admin, p.a, "hyperv.t_send", send, recv, p.b, vmB, pairPath)
	refused("another VM", err, hyperv.CodePairMismatch)
	_, err = p.send(p.admin, uuid.New(), recv)
	refused("a send the receive does not name", err, hyperv.CodePairMismatch)
	third := p.winmodDevice("HV-C", "windows")
	p.setVersion(third, hvAgent)
	p.inventory(third, "1 hour", false, false)
	_, err = p.half(p.admin, third, "hyperv.t_send", send, recv, p.b, vmA, pairPath)
	refused("a send from a host the receive does not wait for", err, hyperv.CodePairMismatch)
	_, err = p.half(p.admin, p.a, "hyperv.t_send", send, otherOp, p.b, vmA, pairPath)
	refused("a send naming an operation that is no receive", err, hyperv.CodePairMismatch)
	// The send needs the permission at B's site too.
	if _, err = p.send(p.siteAdmin, send, recv); err == nil {
		t.Error("a site administrator of A only started the send to B")
	}

	// Read more than two minutes ago: not ready. Made more than an hour ago: stale.
	p.exec(`UPDATE hyperv_operations SET last_observed_at = now() - interval '3 minutes' WHERE id = $1`, recv)
	_, err = p.send(p.admin, send, recv)
	refused("a receive read three minutes ago", err, hyperv.CodeReceiveNotReady)
	p.exec(`UPDATE hyperv_operations SET last_observed_at = now(), created_at = now() - interval '61 minutes' WHERE id = $1`, recv)
	_, err = p.send(p.admin, send, recv)
	refused("a receive made 61 minutes ago", err, hyperv.CodeReceiveStale)
	p.exec(`UPDATE hyperv_operations SET created_at = now() - interval '5 minutes' WHERE id = $1`, recv)

	// Anything else open on the VM refuses, on A as on B: the exemption is for the pair only.
	if _, err := p.op(p.admin, uuid.New(), vmA, ""); codeOf(t, err) != "vm_operation_open" {
		t.Errorf("another operation on the VM on A while its receive is open: %v", err)
	}
	if jobs() != before {
		t.Errorf("refusals left %d jobs", jobs()-before)
	}

	// The send binds.
	if _, err := p.send(p.admin, send, recv); err != nil {
		t.Fatal(err)
	}
	if p.detail(send, "role") != "send" || p.detail(send, "pairOpId") != recv.String() ||
		p.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND $2 = ANY (peer_device_ids) AND device_id = $3`, send, p.b, p.a) != 1 {
		t.Errorf("the send's record: %s", p.str(`SELECT detail::text FROM hyperv_operations WHERE id = $1`, send))
	}
	if p.audited("hyperv.operation_recorded", send, p.a) != 1 || p.audited("hyperv.operation_recorded", send, p.b) != 1 {
		t.Error("the send is not audited on both hosts")
	}
	// A second send for the same receive, and the same send again.
	_, err = p.send(p.admin, uuid.New(), recv)
	refused("a second send", err, hyperv.CodePairMismatch)
	if _, err := p.send(p.admin, send, recv); err == nil {
		t.Error("the same send twice")
	}
}

// A person releases a receive (op_pair_end) only while no send exists or the send never started; the server only once the move is judged
// not moved. The release is audited on both hosts, and a send can no longer bind to the receive.
func TestHyperVPairEndByAPerson(t *testing.T) {
	p := pairFixtureNew(t)
	recv, send := uuid.New(), uuid.New()
	p.waiting(recv, send)
	end := func(who access.Caller, epoch int) (*WinmodRun, error) {
		return p.svc.RunWinmod(p.ctx, who, WinmodInput{DeviceID: p.b, Action: hyperv.PairEndAction,
			Params: json.RawMessage(fmt.Sprintf(`{"opId":%q,"epoch":%d}`, recv, epoch))})
	}
	if _, err := end(p.admin, 7); codeOf(t, err) != "stale_request" {
		t.Errorf("another epoch: %v", err)
	}
	if _, err := end(p.tech, 1); err == nil {
		t.Error("a technician released a receive")
	}
	// The server does not release a receive with no send on its own.
	if _, err := p.svc.RunWinmod(p.ctx, access.System("hyperv"), WinmodInput{DeviceID: p.b, Action: hyperv.PairEndAction,
		Params: json.RawMessage(fmt.Sprintf(`{"opId":%q,"epoch":1}`, recv)), Automatic: true}); codeOf(t, err) != "move_started" {
		t.Errorf("the system released a receive with no verdict: %v", err)
	}
	// Not on the receive's peer (A): the release is B's.
	if _, err := p.svc.RunWinmod(p.ctx, p.admin, WinmodInput{DeviceID: p.a, Action: hyperv.PairEndAction,
		Params: json.RawMessage(fmt.Sprintf(`{"opId":%q,"epoch":1}`, recv))}); codeOf(t, err) != "not_waiting" {
		t.Errorf("a release sent to the source: %v", err)
	}
	run, err := end(p.admin, 1)
	if err != nil {
		t.Fatal(err)
	}
	if p.detail(recv, "pairEnding") != "person" || p.audited("hyperv.operation_pair_end", recv, p.a) != 1 || p.audited("hyperv.operation_pair_end", recv, p.b) != 1 {
		t.Error("the release is not noted, or not audited on both hosts")
	}
	if _, err := p.send(p.admin, send, recv); codeOf(t, err) != hyperv.CodeReceiveNotReady {
		t.Errorf("a send to a receive being released: %v", err)
	}
	// The host released it: the journal's read settles the record failed.
	p.complete(p.b, run.RunID, hvLine(true, fmt.Sprintf(`{"opId":%q,"epoch":2,"state":"failed","entry":"released","holdDeleted":true}`, recv), ""))
	if p.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND reread`, recv) != 1 {
		t.Error("the release did not ask for a read")
	}
	p.status(p.b, "["+strings.Replace(pairEntry(recv, "migrate_receive", "failed", `[{"name":"folder","state":"done"},{"name":"await","state":"failed","await":true,"error":{"code":"pair_ended"}}]`), `"epoch":1`, `"epoch":2`, 1)+"]", `[]`, 0)
	if p.state(recv) != "failed" || p.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND NOT hold AND settled_at IS NOT NULL`, recv) != 1 {
		t.Errorf("after the release: %s", p.state(recv))
	}

	// A send that started: the person's release is refused (the send is the one to cancel).
	recv2, send2 := uuid.New(), uuid.New()
	p.waiting(recv2, send2)
	if _, err := p.send(p.admin, send2, recv2); err != nil {
		t.Fatal(err)
	}
	if _, err := p.svc.RunWinmod(p.ctx, p.admin, WinmodInput{DeviceID: p.b, Action: hyperv.PairEndAction,
		Params: json.RawMessage(fmt.Sprintf(`{"opId":%q,"epoch":1}`, recv2))}); codeOf(t, err) != "move_started" {
		t.Errorf("a release while the send is recorded: %v", err)
	}
	// Once the send is not_started (its run never delivered), the person may release.
	p.exec(`UPDATE hyperv_operations SET state = 'not_started', settled_at = now(), hold = false WHERE id = $1`, send2)
	r2, err := p.svc.RunWinmod(p.ctx, p.admin, WinmodInput{DeviceID: p.b, Action: hyperv.PairEndAction,
		Params: json.RawMessage(fmt.Sprintf(`{"opId":%q,"epoch":1}`, recv2))})
	if err != nil {
		t.Fatalf("a release after the send never started: %v", err)
	}
	// The host refuses: the VM is there. The record is read again; the journal decides.
	p.exec(`UPDATE hyperv_operations SET reread = false WHERE id = $1`, recv2)
	p.complete(p.b, r2.RunID, hvLine(false, "", `{"code":"vm_arrived","message":"The virtual machine is on this host now."}`))
	if p.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND reread AND settled_at IS NULL`, recv2) != 1 {
		t.Error("a vm_arrived refusal did not ask for a read")
	}
}

// The watcher judges a move only from fresh reads: a send that failed releases B only after a read of A taken after the send settled
// lists the VM; until then it asks for that read (once in ten minutes). The release is sent once, as the system, and its verdict is
// written into both records and audited on both hosts.
func TestHyperVPairWatcherReleasesOnlyAfterAFreshRead(t *testing.T) {
	p := pairFixtureNew(t)
	recv, send := uuid.New(), uuid.New()
	p.waiting(recv, send)
	run, err := p.send(p.admin, send, recv)
	if err != nil {
		t.Fatal(err)
	}
	p.started(p.a, run, send)
	p.status(p.a, "["+pairEntry(send, "migrate_send", "failed", `[{"name":"move","state":"failed"}]`)+"]", `[]`, 0)
	if p.state(send) != "failed" {
		t.Fatalf("the send: %s", p.state(send))
	}
	tick := func() {
		t.Helper()
		if err := p.hv.Tick(p.ctx); err != nil {
			t.Fatal(err)
		}
	}
	// A's inventory is an hour old: older than the send's end. No verdict, no release; a read of A is asked for, once.
	tick()
	tick()
	if v := p.detail(send, "moveVerdict"); v != "" {
		t.Errorf("a verdict without a fresh read: %s", v)
	}
	if p.jobsOf(p.b, hyperv.PairEndAction) != 0 {
		t.Error("B was released without a fresh read of A")
	}
	if n := p.jobsOf(p.a, hyperv.InventoryAction); n != 1 {
		t.Errorf("%d reads of A asked for, want 1", n)
	}
	// A fresh read of A that does not list the VM: unresolved, never released.
	// (A second pair is used for that below; here the read lists it.)
	p.inventory(p.a, "0 seconds", true, true)
	tick()
	if v := p.detail(send, "moveVerdict"); v != hyperv.VerdictNotMoved || p.detail(recv, "moveVerdict") != hyperv.VerdictNotMoved {
		t.Fatalf("the verdict: %q %q", v, p.detail(recv, "moveVerdict"))
	}
	if p.audited("hyperv.move_not_moved", send, p.a) != 1 || p.audited("hyperv.move_not_moved", send, p.b) != 1 {
		t.Error("the verdict is not audited on both hosts")
	}
	if p.jobsOf(p.b, hyperv.PairEndAction) != 1 || p.detail(recv, "pairEndSentAt") == "" || p.detail(recv, "pairEnding") != "system" {
		t.Errorf("the release: %d jobs, sent at %q, ending %q", p.jobsOf(p.b, hyperv.PairEndAction), p.detail(recv, "pairEndSentAt"), p.detail(recv, "pairEnding"))
	}
	params := p.str(`SELECT j.params::text FROM jobs j JOIN job_runs r ON r.job_id = j.id WHERE r.device_id = $1 AND j.winmod->>'action' = $2`, p.b, hyperv.PairEndAction)
	if !strings.Contains(params, recv.String()) || !strings.Contains(params, `"epoch": 1`) && !strings.Contains(params, `"epoch":1`) {
		t.Errorf("the release's parameters: %s", params)
	}
	tick()
	if p.jobsOf(p.b, hyperv.PairEndAction) != 1 {
		t.Error("the release was sent twice within ten minutes")
	}
	// After ten minutes with the receive still open, it is sent again.
	p.exec(`UPDATE hyperv_operations SET detail = detail || jsonb_build_object('pairEndSentAt', (now() - interval '11 minutes')::text) WHERE id = $1`, recv)
	tick()
	if p.jobsOf(p.b, hyperv.PairEndAction) != 2 {
		t.Errorf("%d releases after ten minutes, want 2", p.jobsOf(p.b, hyperv.PairEndAction))
	}
}

// A receive whose send never starts is released by the server once it is ReceiveMaxAge old, the way Cancel the move releases it: as the
// system, once in ten minutes, audited on both hosts, and the release frees Hyper-V on both. A younger receive, and one whose send
// started, are left alone.
func TestHyperVPairReceiveWithNoSendExpires(t *testing.T) {
	p := pairFixtureNew(t)
	recv, send := uuid.New(), uuid.New()
	p.waiting(recv, send)
	tick := func() {
		t.Helper()
		if err := p.hv.Tick(p.ctx); err != nil {
			t.Fatal(err)
		}
	}
	releases := func() int { return p.jobsOf(p.b, hyperv.PairEndAction) }
	p.exec(`UPDATE hyperv_operations SET created_at = now() - interval '59 minutes' WHERE id = $1`, recv)
	tick()
	if releases() != 0 || p.detail(recv, "pairEnding") != "" {
		t.Fatal("a receive younger than an hour was released")
	}
	p.exec(`UPDATE hyperv_operations SET created_at = now() - interval '61 minutes' WHERE id = $1`, recv)
	tick()
	tick()
	if releases() != 1 || p.detail(recv, "pairEnding") != "system" || p.detail(recv, "pairEndSentAt") == "" {
		t.Fatalf("the release: %d jobs, ending %q", releases(), p.detail(recv, "pairEnding"))
	}
	if p.audited("hyperv.operation_pair_end", recv, p.a) != 1 || p.audited("hyperv.operation_pair_end", recv, p.b) != 1 {
		t.Error("the release is not audited on both hosts")
	}
	if p.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.operation_pair_end' AND target_id = $1 AND details->>'reason' <> ''`, recv.String()) != 2 {
		t.Error("the audit rows do not say why")
	}
	// The host released it: the record settles failed and holds nothing.
	run := p.str(`SELECT r.id::text FROM jobs j JOIN job_runs r ON r.job_id = j.id WHERE r.device_id = $1 AND j.winmod->>'action' = $2`, p.b, hyperv.PairEndAction)
	p.complete(p.b, uuid.MustParse(run), hvLine(true, fmt.Sprintf(`{"opId":%q,"epoch":2,"state":"failed","entry":"released","holdDeleted":true}`, recv), ""))
	p.status(p.b, "["+strings.Replace(pairEntry(recv, "migrate_receive", "failed", `[{"name":"folder","state":"done"},{"name":"await","state":"failed","await":true,"error":{"code":"pair_ended"}}]`), `"epoch":1`, `"epoch":2`, 1)+"]", `[]`, 0)
	if p.state(recv) != "failed" || p.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND NOT hold AND settled_at IS NOT NULL`, recv) != 1 {
		t.Errorf("after the release: %s", p.state(recv))
	}
	p.exec(`UPDATE hyperv_operations SET detail = detail - 'pairEndSentAt' WHERE id = $1`, recv)
	tick()
	if releases() != 1 {
		t.Error("an ended receive was released again")
	}

	// A receive whose send started is the send's to end, however old it is.
	recv2, send2 := uuid.New(), uuid.New()
	p.waiting(recv2, send2)
	sr, err := p.send(p.admin, send2, recv2)
	if err != nil {
		t.Fatal(err)
	}
	p.started(p.a, sr, send2)
	p.exec(`UPDATE hyperv_operations SET created_at = now() - interval '3 hours' WHERE id = $1`, recv2)
	tick()
	if releases() != 1 || p.detail(recv2, "pairEnding") != "" {
		t.Error("a receive with a started send was released")
	}
	// Once that send is known never to have started, the receive expires too.
	p.exec(`UPDATE hyperv_operations SET state = 'not_started', settled_at = now(), hold = false WHERE id = $1`, send2)
	tick()
	if releases() != 2 {
		t.Errorf("%d releases, want 2", releases())
	}
}

// The verdict table on real records: moved carries the guest link from A to B (a linked guest stays linked); an unresolved move raises
// hyperv_move_unresolved on both hosts, once, critical when fresh reads show the VM running on neither.
func TestHyperVPairVerdicts(t *testing.T) {
	p := pairFixtureNew(t)
	tick := func() {
		t.Helper()
		if err := p.hv.Tick(p.ctx); err != nil {
			t.Fatal(err)
		}
	}
	pair := func(sendState, recvState string) (uuid.UUID, uuid.UUID) {
		t.Helper()
		recv, send := uuid.New(), uuid.New()
		// The console reads A before a move (the last move's end dropped its snapshots).
		p.inventory(p.a, "1 hour", true, true)
		p.waiting(recv, send)
		run, err := p.send(p.admin, send, recv)
		if err != nil {
			t.Fatal(err)
		}
		p.started(p.a, run, send)
		p.status(p.a, "["+pairEntry(send, "migrate_send", sendState, `[{"name":"move","state":"done"}]`)+"]", `[]`, 0)
		steps := awaited
		if recvState != "succeeded" {
			steps = `[{"name":"folder","state":"done"},{"name":"await","state":"failed","await":true}]`
		}
		p.status(p.b, "["+pairEntry(recv, "migrate_receive", recvState, steps)+"]", `[]`, 0)
		return recv, send
	}

	// Moved: the guest link goes to B.
	guest := p.device(p.hq, "GUEST-1", "windows")
	p.exec(`INSERT INTO hyperv_guests (host_device_id, vm_id, organization_id, site_id, vm_name, guest_device_id, link_state, link_basis, decided_at)
		VALUES ($1, $2, $3, $4, 'guest-1', $5, 'linked', 'operator', now())`, p.a, vmA, p.acme, p.hq, guest)
	recv, send := pair("succeeded", "succeeded")
	tick()
	if p.detail(send, "moveVerdict") != hyperv.VerdictMoved || p.detail(recv, "moveVerdict") != hyperv.VerdictMoved {
		t.Fatalf("the verdict of a move: %q", p.detail(send, "moveVerdict"))
	}
	if p.count(`SELECT count(*) FROM hyperv_guests WHERE host_device_id = $1`, p.a) != 0 ||
		p.count(`SELECT count(*) FROM hyperv_guests WHERE host_device_id = $1 AND vm_id = $2 AND guest_device_id = $3 AND link_state = 'linked' AND link_basis = 'operator' AND site_id = $4`,
			p.b, vmA, guest, p.branch) != 1 {
		t.Error("the guest link did not move to B")
	}
	if p.audited("hyperv.guest_link_moved", send, p.a) != 1 || p.audited("hyperv.guest_link_moved", send, p.b) != 1 {
		t.Error("the link's move is not audited on both hosts")
	}
	if p.jobsOf(p.b, hyperv.PairEndAction) != 0 {
		t.Error("a moved VM's receive was released")
	}

	// Unresolved: the send succeeded and the receive did not see the VM. Fresh reads show it on neither host.
	p.exec(`DELETE FROM hyperv_guests`)
	_, send2 := pair("succeeded", "failed")
	p.inventory(p.a, "0 seconds", false, false)
	p.inventory(p.b, "0 seconds", false, false)
	tick()
	tick()
	if p.detail(send2, "moveVerdict") != hyperv.VerdictUnresolved {
		t.Fatalf("the verdict: %q", p.detail(send2, "moveVerdict"))
	}
	for _, dev := range []uuid.UUID{p.a, p.b} {
		if p.count(`SELECT count(*) FROM alerts WHERE device_id = $1 AND kind = $2 AND subject = $3 AND status <> 'resolved' AND severity = 'critical'`,
			dev, hyperv.AlertMoveUnresolved, send2.String()) != 1 {
			t.Errorf("no critical unresolved alert on %s: %s", dev, p.str(`SELECT coalesce(string_agg(severity || ' ' || detail, ' | '), '') FROM alerts WHERE kind = $1`, hyperv.AlertMoveUnresolved))
		}
	}
	// A read that shows it running on B makes it a warning (it runs somewhere); the alert stays until a person resolves it.
	p.inventory(p.b, "0 seconds", true, true)
	tick()
	if p.count(`SELECT count(*) FROM alerts WHERE kind = $1 AND subject = $2 AND status <> 'resolved' AND severity = 'warning'`, hyperv.AlertMoveUnresolved, send2.String()) != 2 {
		t.Error("the alert was not judged again")
	}
	// The monitoring reconcile does not close a policyless alert.
	if !slices.Contains(monitoring.PolicylessKinds, hyperv.AlertMoveUnresolved) {
		t.Error("hyperv_move_unresolved is not policyless")
	}

	// A failed send whose receive saw the VM arrive: unresolved, never not_moved.
	_, send3 := pair("failed", "succeeded")
	p.inventory(p.a, "0 seconds", true, false)
	tick()
	if p.detail(send3, "moveVerdict") != hyperv.VerdictUnresolved {
		t.Errorf("a failed send with an arrived VM: %q", p.detail(send3, "moveVerdict"))
	}
}

// Deleting a pair's leftovers waits until both hosts were read after both halves settled; the VM IDs of the organization's moves of the
// last 30 days are listed whatever the inventories say.
func TestHyperVPairLeftoversAndRegisteredIDs(t *testing.T) {
	p := pairFixtureNew(t)
	recv, send := uuid.New(), uuid.New()
	p.waiting(recv, send)
	run, err := p.send(p.admin, send, recv)
	if err != nil {
		t.Fatal(err)
	}
	p.started(p.a, run, send)
	p.status(p.a, "["+pairEntry(send, "migrate_send", "succeeded", `[{"name":"move","state":"done"}]`)+"]", `[]`, 0)
	// Neither inventory lists the VM now (A's fresh, B's not yet): the ID is still sent.
	p.inventory(p.a, "0 seconds", false, false)
	list, err := p.svc.RunWinmod(p.ctx, p.admin, WinmodInput{DeviceID: p.b, Action: "hyperv.leftovers_list", Params: json.RawMessage(`{}`)})
	if err != nil {
		t.Fatal(err)
	}
	if got := jsonOf(p.jobParams(list.JobID)["_registeredVmIds"]); !strings.Contains(got, vmA[:8]) {
		t.Errorf("the moved VM is not listed: %s", got)
	}
	// The list says what the delete would say, and the delete's codes follow below.
	unread := func(dev uuid.UUID) string {
		t.Helper()
		l, err := p.svc.RunWinmod(p.ctx, p.admin, WinmodInput{DeviceID: dev, Action: "hyperv.leftovers_list", Params: json.RawMessage(`{}`)})
		if err != nil {
			t.Fatal(err)
		}
		s, _ := p.jobParams(l.JobID)["_unreadOps"].(string)
		return s
	}
	if got := unread(p.b); got != recv.String() {
		t.Errorf("the open receive's leftovers: _unreadOps %q", got)
	}
	del := func(dev uuid.UUID, name string, op uuid.UUID) error {
		params := fmt.Sprintf(`{"opId":%q,"device":%q,"items":"%s:0"}`, uuid.New(), name, op)
		_, err := p.svc.RunWinmod(p.ctx, p.admin, WinmodInput{DeviceID: dev, Action: "hyperv.leftovers_delete", Params: json.RawMessage(params), Confirm: "hyperv.leftovers_delete:" + name})
		return err
	}
	// The receive is still open.
	if err := del(p.b, "HV-B", recv); codeOf(t, err) != "peer_inventory_stale" {
		t.Errorf("deleting a pair's leftovers while a half is open: %v", err)
	}
	p.status(p.b, "["+pairEntry(recv, "migrate_receive", "succeeded", awaited)+"]", `[]`, 0)
	// Both settled; B's inventory is older than that.
	if err := del(p.a, "HV-A", send); codeOf(t, err) != "peer_inventory_stale" {
		t.Errorf("deleting before both hosts were read: %v", err)
	}
	p.exec(`UPDATE hyperv_operations SET settled_at = now() - interval '1 minute' WHERE id = ANY ($1)`, []uuid.UUID{recv, send})
	p.inventory(p.a, "0 seconds", false, false)
	p.inventory(p.b, "0 seconds", true, false)
	if err := del(p.a, "HV-A", send); err != nil {
		t.Errorf("deleting after both hosts were read: %v", err)
	}
	if got := unread(p.a); got != "" {
		t.Errorf("after both hosts were read: _unreadOps %q", got)
	}
}

// A host whose virtual machines were not read for a day makes every leftover wait, the list says so, and the server
// reads that host by itself.
func TestHyperVLeftoversReadTheStaleHost(t *testing.T) {
	p := pairFixtureNew(t)
	p.inventory(p.b, "48 hours", false, false)
	list, err := p.svc.RunWinmod(p.ctx, p.admin, WinmodInput{DeviceID: p.a, Action: "hyperv.leftovers_list", Params: json.RawMessage(`{}`)})
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := p.jobParams(list.JobID)["_unreadOps"].(string); got != "*" {
		t.Errorf("_unreadOps %q", got)
	}
	if n := p.jobsOf(p.b, "hyperv.inventory"); n != 0 {
		t.Fatalf("read before the watcher's pass: %d", n)
	}
	for range 2 {
		if err := p.hv.Tick(p.ctx); err != nil {
			t.Fatal(err)
		}
	}
	if n := p.jobsOf(p.b, "hyperv.inventory"); n != 1 {
		t.Errorf("inventory reads of the stale host: %d", n)
	}
	if n := p.jobsOf(p.a, "hyperv.inventory"); n != 0 {
		t.Errorf("inventory reads of the fresh host: %d", n)
	}
}

// An entry that ended comes as a summary, without its steps: the record settles, is read once more by its ID and then
// shows its steps as they ended. A released receive no longer says that it holds restarts.
func TestHyperVSettledRecordIsReadOnce(t *testing.T) {
	p := pairFixtureNew(t)
	recv, send := uuid.New(), uuid.New()
	p.waiting(recv, send)
	p.exec(`UPDATE hyperv_operations SET safe_state = '{"code":"migrate_receive.await","text":"This host holds restarts."}' WHERE id = $1`, recv)
	entry := func(extra string) string {
		return fmt.Sprintf(`[{"opId":%q,"kind":"migrate_receive","action":"hyperv.t_receive","vmId":%q,"state":"failed","epoch":2,"percent":50,"safeState":{"code":"migrate_receive.await","text":"This host holds restarts."},"error":{"code":"pair_ended","message":"This host was released."}%s}]`, recv, vmA, extra)
	}
	row := func() (steps, safe string, reread bool) {
		t.Helper()
		const q = ` FROM hyperv_operations WHERE id = $1`
		steps = p.str(`SELECT steps::text`+q, recv)
		safe = p.str(`SELECT coalesce(safe_state->>'code', '')`+q, recv)
		reread = p.str(`SELECT reread::text`+q, recv) == "true"
		return steps, safe, reread
	}
	p.status(p.b, entry(""), `[]`, 0)
	steps, safe, reread := row()
	if p.state(recv) != "failed" || safe != "migrate_receive.released" || !reread || !strings.Contains(steps, `"running"`) {
		t.Fatalf("after the summary: state %s, safe %s, reread %v, steps %s", p.state(recv), safe, reread, steps)
	}
	p.status(p.b, entry(`,"steps":[{"name":"folder","state":"done"},{"name":"await","state":"failed","await":true}]`), `[]`, 0)
	steps, safe, reread = row()
	if safe != "migrate_receive.released" || reread || strings.Contains(steps, `"running"`) || !strings.Contains(steps, `"failed"`) {
		t.Errorf("after the full read: safe %s, reread %v, steps %s", safe, reread, steps)
	}
}

// TestHyperVEndedRecordShowsItsSteps: a record that succeeded between two reads comes as a summary with no steps, and the
// next read by ID gives them. The same for every kind (seen on real hosts for failover, reverse and replica setup).
func TestHyperVEndedRecordShowsItsSteps(t *testing.T) {
	p := pairFixtureNew(t)
	for _, kind := range []string{"replica_failover_unplanned", "replica_reverse", "replica_configure"} {
		recv, send := uuid.New(), uuid.New()
		p.waiting(recv, send)
		p.exec(`UPDATE hyperv_operations SET kind = $2, steps = '[{"name":"start","state":"pending"}]' WHERE id = $1`, recv, kind)
		entry := func(extra string) string {
			return fmt.Sprintf(`[{"opId":%q,"kind":%q,"action":"hyperv.t_receive","vmId":%q,"state":"succeeded","epoch":2,"percent":100%s}]`, recv, kind, vmA, extra)
		}
		p.status(p.b, entry(""), `[]`, 0)
		p.status(p.b, entry(`,"steps":[{"name":"start","state":"done"}]`), `[]`, 0)
		if got := p.str(`SELECT state || ' ' || (steps->0->>'state') FROM hyperv_operations WHERE id = $1`, recv); got != "succeeded done" {
			t.Errorf("%s: %s", kind, got)
		}
		p.exec(`DELETE FROM hyperv_operations WHERE id = $1`, recv)
	}
}

// TestHyperVPairSendPassesTheChangeGate: with the device-change gate joined as app.go joins it, a send starts on A while
// its own receive waits on B with A as its peer (rc.56 refused it: revert_pending). The gate still counts that receive
// against anything else on A.
func TestHyperVPairSendPassesTheChangeGate(t *testing.T) {
	p := pairFixtureNew(t)
	p.joinChanges()
	recv, send := uuid.New(), uuid.New()
	p.waiting(recv, send)
	if _, err := p.op(p.admin, uuid.New(), vmA, ""); codeOf(t, err) != hyperv.CodeOperationOpen {
		t.Errorf("another operation on A while the receive waits: %v", err)
	}
	if _, err := p.send(p.admin, send, recv); err != nil {
		t.Fatalf("the send: %v", err)
	}
	if p.count(`SELECT count(*) FROM hyperv_operations WHERE id = $1 AND settled_at IS NULL AND device_id = $2`, send, p.a) != 1 {
		t.Error("the send has no open record on A")
	}
}

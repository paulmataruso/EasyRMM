//go:build integration

package agentinstall

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// A watcher that runs: it ends an install that ran out of time, purges, and stops when its context ends.
func TestRunFollowsInstallsUntilItsContextEnds(t *testing.T) {
	f := newFix(t)
	f.svc.poll = 20 * time.Millisecond
	x := f.install()
	f.exec(`UPDATE hyperv_agent_installs SET state = 'pending', created_at = now() - interval '5 minutes' WHERE id = $1`, x.ID)
	ctx, cancel := context.WithCancel(f.ctx)
	done := make(chan struct{})
	go func() { f.svc.Run(ctx); close(done) }()
	deadline := time.Now().Add(20 * time.Second)
	for f.state(x.ID) != hvaccess.InstallStateFailed && time.Now().Before(deadline) {
		time.Sleep(50 * time.Millisecond)
	}
	cancel()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("the watcher did not stop")
	}
	if f.state(x.ID) != hvaccess.InstallStateFailed || !f.tokenRevoked(x.ID) {
		t.Fatalf("the watcher did not end the pending install: %s", f.state(x.ID))
	}
}

// What settles an enrolled install: the window, the agent being online, and a VM that is linked to another computer already.
func TestSettlingAnEnrolledInstall(t *testing.T) {
	f := newFix(t)
	x := f.install()
	f.result(actionStart, f.host, x.ID, true, map[string]any{}, "")
	dev, err := f.enroll(f.tokenOf(), "web-01")
	if err != nil {
		t.Fatal(err)
	}
	d := uuid.MustParse(dev)
	f.exec(`UPDATE devices SET agent_last_seen_at = now() - interval '1 hour' WHERE id = $1`, d)
	// the window is closed but the agent is not online: still enrolled
	f.exec(`UPDATE hyperv_agent_installs SET detail = detail || jsonb_build_object('enrolledAt', to_char(now() - interval '20 minutes', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')) WHERE id = $1`, x.ID)
	f.svc.Tick(f.ctx)
	if f.state(x.ID) != hvaccess.InstallStateEnrolled {
		t.Fatalf("state %s", f.state(x.ID))
	}
	// online, with no hardware report: done after the window, still unconfirmed
	f.exec(`UPDATE devices SET agent_last_seen_at = now() WHERE id = $1`, d)
	f.svc.Tick(f.ctx)
	got, _ := f.svc.Get(f.ctx, f.admin, x.ID)
	if got.State != hvaccess.InstallStateDone || got.LinkEvidence != hvaccess.LinkEvidenceInstallTokenUnconfirmed {
		t.Fatalf("%+v", got)
	}
	// An install whose VM is linked to another computer already links nothing and asks a person.
	f.exec(`UPDATE devices SET agent_last_seen_at = now() - interval '1 hour' WHERE id = $1`, d)
	y := f.install()
	f.result(actionStart, f.host, y.ID, true, map[string]any{}, "")
	f.exec(`UPDATE hyperv_guests SET guest_device_id = $2, link_state = 'linked', link_basis = 'operator' WHERE vm_id = $1`, f.vm, f.computer(f.org, f.site1, "other", true))
	dev2, err := f.enroll(f.tokenOf(), "web-01-b")
	if err != nil {
		t.Fatal(err)
	}
	got, _ = f.svc.Get(f.ctx, f.admin, y.ID)
	if got.State != hvaccess.InstallStateEnrolledUnverified || got.LinkEvidence != "" || got.Device == nil || got.Device.ID.String() != dev2 {
		t.Fatalf("%+v", got)
	}
	if f.text(`SELECT link_basis FROM hyperv_guests WHERE vm_id = $1`, f.vm) != "operator" {
		t.Error("a person's link was overwritten")
	}
}

// rc.39 proof 5b: a link to a computer that is offline, or to one that was deleted (the foreign key left the VM "linked" to nothing), is
// stale. The install's new computer takes its place at once, the old one is never proposed again, and the audit row says so.
func TestAStaleLinkIsReplacedByTheInstallsComputer(t *testing.T) {
	for _, tc := range []struct {
		name  string
		stale func(f *fix) uuid.UUID
	}{
		{"an offline computer", func(f *fix) uuid.UUID {
			old := f.computer(f.org, f.site1, "old-hv-win-a", false)
			f.exec(`UPDATE hyperv_guests SET guest_device_id = $2, link_state = 'linked', link_basis = 'operator' WHERE vm_id = $1`, f.vm, old)
			return old
		}},
		{"a deleted computer", func(f *fix) uuid.UUID {
			f.exec(`UPDATE hyperv_guests SET guest_device_id = NULL, link_state = 'linked', link_basis = 'operator' WHERE vm_id = $1`, f.vm)
			return uuid.Nil
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := newFix(t)
			old := tc.stale(f)
			x := f.install()
			f.result(actionStart, f.host, x.ID, true, map[string]any{}, "")
			dev, err := f.enroll(f.tokenOf(), "hv-win-a")
			if err != nil {
				t.Fatal(err)
			}
			got, _ := f.svc.Get(f.ctx, f.admin, x.ID)
			if got.State != hvaccess.InstallStateEnrolled || got.LinkEvidence != hvaccess.LinkEvidenceInstallTokenUnconfirmed || got.FailureCode != "" {
				t.Fatalf("%+v", got)
			}
			if f.text(`SELECT guest_device_id::text FROM hyperv_guests WHERE vm_id = $1`, f.vm) != dev || f.text(`SELECT link_state FROM hyperv_guests WHERE vm_id = $1`, f.vm) != "linked" {
				t.Error("the VM is not linked to the new computer")
			}
			if old != uuid.Nil && f.count(`SELECT count(*) FROM hyperv_guests WHERE vm_id = $1 AND $2 = ANY (refused)`, f.vm, old) != 1 {
				t.Error("the old computer may be proposed again")
			}
		})
	}
}

// What the first requests of the dialog refuse.
func TestFirstRequestsRefuse(t *testing.T) {
	f := newFix(t)
	acct := func() Account { return Account{User: "u", Password: hvaccess.Secret("pw")} }
	// a host that is not a Windows computer, or has no inventory, or whose inventory does not list the VM
	linux := f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at) VALUES ($1, $2, 'lin', 'lin', 'linux', decode(repeat('ab', 32), 'hex'), now()) RETURNING id`, f.org, f.site1)
	if _, err := f.svc.Options(f.ctx, f.admin, linux, f.vm); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a Linux host: %v", err)
	}
	if _, err := f.svc.Probe(f.ctx, f.admin, f.host2, f.vm); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a host with no inventory: %v", err)
	}
	f.exec(`UPDATE windows_module_snapshots SET data = '{"vms": "garbage"}' WHERE device_id = $1`, f.host)
	if _, err := f.svc.Probe(f.ctx, f.admin, f.host, f.vm); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("an unreadable inventory: %v", err)
	}
	f.inventory(f.host, f.vm, "web-01", "off")
	if _, err := f.svc.Check(f.ctx, f.admin, CheckInput{Host: f.host, VMID: f.vm, ServerURL: serverURL, Account: acct()}); code(err) != "vm_not_running" {
		t.Errorf("a check of an off VM: %v", err)
	}
	if _, err := f.svc.Check(f.ctx, f.admin, CheckInput{Host: f.host, VMID: f.vm, ServerURL: serverURL}); err == nil {
		t.Error("a check with no account")
	}
	if _, err := f.svc.Check(f.ctx, f.admin, CheckInput{Host: f.host, VMID: "nope", ServerURL: serverURL, Account: acct()}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a bad VM ID: %v", err)
	}
	// the system caller and a caller with no principal never start an install
	if _, err := f.svc.Options(f.ctx, access.System("x"), f.host, f.vm); err == nil {
		t.Error("the system started an install dialog")
	}
	if _, err := f.svc.Cleanup(f.ctx, f.admin, CleanupInput{ID: uuid.New(), Account: acct(), Confirm: "cleanup:x"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("an unknown install: %v", err)
	}
}

type failingTokens struct{ err error }

func (f failingTokens) CreateInstallToken(context.Context, access.Caller, uuid.UUID, string, time.Duration) (uuid.UUID, string, error) {
	return uuid.Nil, "", f.err
}

// A token that cannot be made ends the install at once, with its code, and leaves the VM free.
func TestATokenThatCannotBeMadeEndsTheInstall(t *testing.T) {
	f := newFix(t)
	svc, err := New(f.db, f.svc.audit, f.jobs, failingTokens{apperr.Conflict("token_broken", "x")}, nil)
	if err != nil {
		t.Fatal(err)
	}
	svc.SetAddresses(func() []Address { return []Address{{URL: serverURL}} })
	_, err = svc.Install(f.ctx, f.admin, f.request(f.green(f.host, f.vm)))
	if code(err) != "token_broken" {
		t.Fatalf("%v", err)
	}
	id := f.id(`SELECT id FROM hyperv_agent_installs`)
	if f.state(id) != hvaccess.InstallStateFailed || f.text(`SELECT failure_code FROM hyperv_agent_installs`) != "token_broken" || f.jobs.count(actionStart) != 0 {
		t.Fatalf("state %s", f.state(id))
	}
	// the VM is free for another
	if _, err := f.svc.Install(f.ctx, f.admin, f.request(f.green(f.host, f.vm))); err != nil {
		t.Fatal(err)
	}
}

// A start that is answered twice, or after the install ended, changes nothing.
func TestResultsOfAnEndedInstallChangeNothing(t *testing.T) {
	f := newFix(t)
	x := f.install()
	f.result(actionStart, f.host, x.ID, true, map[string]any{}, "")
	f.result(actionStart, f.host, x.ID, true, map[string]any{}, "")
	if f.state(x.ID) != hvaccess.InstallStateInstalling {
		t.Fatalf("state %s", f.state(x.ID))
	}
	if _, err := f.svc.Cancel(f.ctx, f.admin, x.ID); err != nil {
		t.Fatal(err)
	}
	f.result(actionStart, f.host, x.ID, true, map[string]any{}, "")
	f.result(actionStatus, f.host, x.ID, true, map[string]any{"known": true, "step": "downloading", "vmState": "running"}, "")
	f.result(actionStatus, f.host, x.ID, false, nil, "x")
	if f.state(x.ID) != hvaccess.InstallStateCanceled {
		t.Fatalf("state %s", f.state(x.ID))
	}
	if got, _ := f.svc.Get(f.ctx, f.admin, x.ID); got.Step == "downloading" {
		t.Error("a result of an ended install moved its progress")
	}
	// A status result with a state of the VM that stops nothing (paused, starting) leaves an install alone
	y := f.install()
	f.result(actionStart, f.host, y.ID, true, map[string]any{}, "")
	for _, st := range []string{"paused", "starting", ""} {
		f.result(actionStatus, f.host, y.ID, true, map[string]any{"known": false, "vmState": st}, "")
	}
	if f.state(y.ID) != hvaccess.InstallStateInstalling {
		t.Fatalf("state %s", f.state(y.ID))
	}
	// a start that ends in a refusal with a code that is no code
	f.exec(`UPDATE hyperv_agent_installs SET state = 'starting' WHERE id = $1`, y.ID)
	f.result(actionStart, f.host, y.ID, false, nil, "<b>no</b>")
	if f.text(`SELECT failure_code FROM hyperv_agent_installs WHERE id = $1`, y.ID) != "install_failed" {
		t.Error("a refusal that is no code was kept")
	}
}

// rc.39 proof: an install that is canceled (or fails) leaves no agent-less "discovered" computer behind. MeshCentral's node sync makes one for a
// MeshAgent that connected before the EasyRMM agent enrolled; the install takes the one made since it began, named as the VM, and hands its node
// to the retired list so the sync does not make it again. Another computer of the same site is never touched.
func TestAnEndedInstallDropsTheDiscoveredRecordOfItsVM(t *testing.T) {
	f := newFix(t)
	x := f.install()
	f.result(actionStart, f.host, x.ID, true, map[string]any{}, "")
	mk := func(name, node string, created string) uuid.UUID {
		return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, mesh_node_id, remote_online, created_at)
			VALUES ($1, $2, $3, $3, 'windows', $4, true, `+created+`) RETURNING id`, f.org, f.site1, name, node)
	}
	mine := mk(x.VMName, "node//mine", "now()")
	older := mk(x.VMName+"-old", "node//older", "now() - interval '1 day'")
	before := mk(x.VMName, "node//before", "now() - interval '1 day'")
	if _, err := f.svc.Cancel(f.ctx, f.admin, x.ID); err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM devices WHERE id = $1`, mine) != 0 {
		t.Error("the discovered record of the VM is still there")
	}
	if f.count(`SELECT count(*) FROM retired_devices WHERE device_id = $1 AND mesh_node_id = 'node//mine'`, mine) != 1 {
		t.Error("its node is not on the retired list")
	}
	if f.count(`SELECT count(*) FROM devices WHERE id = ANY ($1)`, []uuid.UUID{older, before}) != 2 {
		t.Error("another computer was removed")
	}
}

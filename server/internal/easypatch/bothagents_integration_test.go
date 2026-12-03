//go:build integration

package easypatch

import (
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
)

// The both-agents rule (ADR-0098): every managed computer has the EasyRMM
// agent and the EasyPatch agent, linked to it.

func (f *installFixture) check(device uuid.UUID) devices.PatchingAgent {
	f.t.Helper()
	var p devices.PatchingAgent
	err := f.fixture.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) (err error) {
		p, err = devices.PatchingAgentOf(f.ctx, tx, device)
		return err
	})
	if err != nil {
		f.t.Fatal(err)
	}
	return p
}

func TestBothAgentsCheck(t *testing.T) {
	f := newInstall(t)
	want := func(d uuid.UUID, state, reason string) {
		t.Helper()
		if p := f.check(d); p.State != state || !strings.Contains(p.Reason, reason) {
			t.Errorf("%s: %+v, want %s %q", d, p, state, reason)
		}
	}
	// No agent, automatic installs off: missing, and why.
	want(f.lin, devices.PatchingAbsent, "automatic installs are off")
	want(f.noInv, devices.PatchingAbsent, "automatic installs are off")
	// Not meant to have one: another platform, no EasyRMM agent, no patching organization.
	want(f.mac, devices.PatchingNotApplicable, "Windows and Linux only")
	want(f.discovered, devices.PatchingNotApplicable, "no EasyRMM agent")
	want(f.globexDevice, devices.PatchingNotApplicable, "not patched")
	// An agent from another engine is not linked, and says why once checked.
	want(f.has, devices.PatchingAbsent, "not installed")
	if _, err := f.svc.SyncLinks(f.ctx); err != nil {
		t.Fatal(err)
	}
	want(f.has, devices.PatchingNotLinked, "endpoint id")
	// An install that waits, is sent, and fails.
	if err := f.svc.SetAutoInstall(f.ctx, f.admin.Actor, f.acme, true); err != nil {
		t.Fatal(err)
	}
	want(f.lin, devices.PatchingAbsent, "not installed yet")
	if _, err := f.svc.InstallAgent(f.ctx, f.admin, ActionInput{DeviceIDs: []uuid.UUID{f.lin}}); err != nil {
		t.Fatal(err)
	}
	want(f.lin, devices.PatchingInstalling, "next check-in")
	p := f.beat(f.lin, &agentproto.EasyPatchInstallStatus{})
	want(f.lin, devices.PatchingInstalling, "installing the EasyPatch agent now")
	f.beat(f.lin, &agentproto.EasyPatchInstallStatus{Last: &agentproto.EasyPatchInstallReport{ID: p.ID, Error: "no systemd"}})
	want(f.lin, devices.PatchingInstallFailed, "no systemd")
	// Linked is the only state without a reason.
	f.exec(`INSERT INTO easypatch_devices (device_id, endpoint_id, state, linked_at) VALUES ($1, gen_random_uuid(), 'linked', now()) ON CONFLICT (device_id) DO UPDATE SET state = 'linked', endpoint_id = excluded.endpoint_id, linked_at = now(), reason = ''`, f.lin)
	want(f.lin, devices.PatchingLinked, "")
	// Patching stopped for the device, and a Quick Assist computer, are not meant to have one.
	f.exec(`INSERT INTO easypatch_opt_outs (device_id) VALUES ($1)`, f.noInv)
	want(f.noInv, devices.PatchingNotApplicable, "stopped")
	f.exec(`UPDATE devices SET quick_assist = true WHERE id = $1`, f.win)
	want(f.win, devices.PatchingNotApplicable, "Quick Assist")
	if res, _ := f.svc.InstallAgent(f.ctx, f.admin, ActionInput{DeviceIDs: []uuid.UUID{f.win}}); res.Failed != 1 || !strings.Contains(res.Results[0].Message, "Quick Assist") {
		t.Errorf("an install on a Quick Assist computer: %+v", res)
	}
	if n, err := f.svc.SweepInstalls(f.ctx); err != nil || f.install(f.win).state != "" {
		t.Errorf("the sweep queued a Quick Assist computer (%d, %v): %+v", n, err, f.install(f.win))
	}
}

func TestEnsureAgent(t *testing.T) {
	f := newInstall(t)
	ctx := f.ctx
	// Missing: the install is queued, once.
	action, ok, msg, err := f.svc.EnsureAgent(ctx, f.admin, f.lin)
	if err != nil || !ok || action != EnsureInstall || !strings.Contains(msg, "next check-in") {
		t.Fatalf("missing: %q %v %q %v", action, ok, msg, err)
	}
	if r := f.install(f.lin); r.state != InstallWaiting || r.automatic {
		t.Fatalf("install: %+v", r)
	}
	if action, ok, _, err = f.svc.EnsureAgent(ctx, f.admin, f.lin); err != nil || !ok || action != EnsureInstall || len(f.audits("patch.agent_install")) != 1 {
		t.Fatalf("again: %q %v %v", action, ok, err)
	}
	// A failed install is tried again from the start.
	p := f.beat(f.lin, &agentproto.EasyPatchInstallStatus{})
	f.beat(f.lin, &agentproto.EasyPatchInstallStatus{Last: &agentproto.EasyPatchInstallReport{ID: p.ID, Error: "no systemd"}})
	if _, ok, _, err = f.svc.EnsureAgent(ctx, f.admin, f.lin); err != nil || !ok || f.install(f.lin).state != InstallWaiting {
		t.Fatalf("after a failure: %v %v %+v", ok, err, f.install(f.lin))
	}
	// An agent of another engine cannot be installed over: its link is checked again.
	if _, err := f.svc.SyncLinks(ctx); err != nil {
		t.Fatal(err)
	}
	f.exec(`UPDATE easypatch_devices SET checked_at = now() WHERE device_id = $1`, f.has)
	action, ok, msg, err = f.svc.EnsureAgent(ctx, f.admin, f.has)
	if err != nil || !ok || action != EnsureRelink || !strings.Contains(msg, "within a minute") {
		t.Fatalf("not linked: %q %v %q %v", action, ok, msg, err)
	}
	var due bool
	if err := f.fixture.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT checked_at IS NULL FROM easypatch_devices WHERE device_id = $1`, f.has).Scan(&due)
	}); err != nil || !due {
		t.Fatalf("the link is not due: %v %v", due, err)
	}
	// What cannot be installed says why, and starts nothing.
	action, ok, msg, err = f.svc.EnsureAgent(ctx, f.admin, f.x86)
	if err != nil || ok || action != EnsureInstall || !strings.Contains(msg, "386") {
		t.Fatalf("no package for the processor: %q %v %q %v", action, ok, msg, err)
	}
	// A device with both agents, and one not meant to have one, need nothing.
	f.exec(`INSERT INTO easypatch_devices (device_id, endpoint_id, state, linked_at) VALUES ($1, gen_random_uuid(), 'linked', now()) ON CONFLICT (device_id) DO UPDATE SET state = 'linked', endpoint_id = excluded.endpoint_id, linked_at = now(), reason = ''`, f.win)
	for _, d := range []uuid.UUID{f.win, f.mac} {
		if action, ok, _, err := f.svc.EnsureAgent(ctx, f.admin, d); err != nil || !ok || action != "" {
			t.Errorf("%s: %q %v %v", d, action, ok, err)
		}
	}
	// Someone who may not manage patching is refused.
	if _, _, _, err := f.svc.EnsureAgent(ctx, f.viewer, f.lin); err == nil {
		t.Error("a read-only user installed")
	}
}

func TestPackageGaps(t *testing.T) {
	f := newInstall(t)
	ctx := f.ctx
	// The engine has packages for Windows x64 and Linux x64 and arm64; none
	// for Windows arm64. The fixture's one 32-bit Linux computer has none
	// either: the engine has no 32-bit agent.
	gaps, err := f.svc.PackageGaps(ctx, f.admin)
	if err != nil || len(gaps) != 1 || gaps[0].Platform != "linux" || gaps[0].Arch != "386" || !strings.Contains(gaps[0].Message, "no EasyPatch agent for Linux on 386 processors") {
		t.Fatalf("one gap yet: %+v %v", gaps, err)
	}
	f.agentDevice(f.acme, f.hq, "arm-01", "windows", "arm64")
	f.agentDevice(f.acme, f.hq, "arm-02", "windows", "arm64")
	gaps, err = f.svc.PackageGaps(ctx, f.admin)
	if err != nil || len(gaps) != 2 {
		t.Fatalf("gaps: %+v %v", gaps, err)
	}
	g := gaps[0] // the most devices first
	if g.Platform != "windows" || g.Arch != "arm64" || g.Devices != 2 || g.Without != 2 ||
		!strings.Contains(g.Message, "no EasyPatch agent package for Windows arm64 (2 devices") {
		t.Errorf("gap: %+v", g)
	}
	// Only people who manage patching hear of it, and only for what they see.
	if gaps, err := f.svc.PackageGaps(ctx, f.viewer); err != nil || len(gaps) != 0 {
		t.Errorf("a viewer: %+v %v", gaps, err)
	}
	if gaps, err := f.svc.PackageGaps(ctx, f.outsider); err != nil || len(gaps) != 0 {
		t.Errorf("another organization's technician: %+v %v", gaps, err)
	}
	// A computer with an agent already counts as running it, but a Quick Assist one does not count.
	f.exec(`UPDATE devices SET quick_assist = true WHERE name IN ('arm-01', 'arm-02')`)
	if gaps, err := f.svc.PackageGaps(ctx, f.admin); err != nil || len(gaps) != 1 || gaps[0].Arch != "386" {
		t.Errorf("Quick Assist computers: %+v %v", gaps, err)
	}
}

// Every way an EasyRMM agent gets onto a computer ends with the EasyPatch
// agent's install queued, then sent: the Windows installer (msi), the Linux
// packages (deb, rpm) and the install command (script) all enroll an agent,
// and what follows is the same for each (the agent reports its inventory; the
// sweep of automatic installs queues the install; the next heartbeat carries
// it). The packages in the instruction fit the platform and processor.
func TestEveryInstallPathEndsWithBothAgents(t *testing.T) {
	f := newInstall(t)
	ctx := f.ctx
	if err := f.svc.SetAutoInstall(ctx, f.admin.Actor, f.acme, true); err != nil {
		t.Fatal(err)
	}
	paths := []struct {
		name, installer, platform, arch string
		formats                         []string
		engineArch                      string
	}{
		{"Windows installer", agentproto.InstallerMSI, "windows", "amd64", []string{agentproto.EasyPatchMSI}, "x64"},
		{"Debian package", agentproto.InstallerDEB, "linux", "amd64", []string{agentproto.EasyPatchDeb, agentproto.EasyPatchRPM}, "x64"},
		{"RPM package", agentproto.InstallerRPM, "linux", "arm64", []string{agentproto.EasyPatchDeb, agentproto.EasyPatchRPM}, "arm64"},
		{"Windows install command", "", "windows", "amd64", []string{agentproto.EasyPatchMSI}, "x64"},
		{"Linux install command", "", "linux", "amd64", []string{agentproto.EasyPatchDeb, agentproto.EasyPatchRPM}, "x64"},
	}
	for i, p := range paths {
		d := f.agentDevice(f.acme, f.hq, "path-"+string(rune('a'+i)), p.platform, p.arch)
		f.exec(`UPDATE devices SET installer = NULLIF($2, '') WHERE id = $1`, d, p.installer)
		// Before its first inventory the device is not judged.
		if p.name == "Windows installer" {
			if n, err := f.svc.SweepInstalls(ctx); err != nil || f.install(d).state != "" {
				t.Fatalf("queued before the inventory (%d, %v)", n, err)
			}
		}
		f.report(d, "", nil)
		if n, err := f.svc.SweepInstalls(ctx); err != nil || n == 0 || f.install(d).state != InstallWaiting || !f.install(d).automatic {
			t.Fatalf("%s: not queued (%d, %v): %+v", p.name, n, err, f.install(d))
		}
		ins := f.beat(d, &agentproto.EasyPatchInstallStatus{})
		if ins == nil || len(ins.Packages) != len(p.formats) {
			t.Fatalf("%s: instruction %+v", p.name, ins)
		}
		for j, pkg := range ins.Packages {
			if pkg.Format != p.formats[j] || pkg.Arch != p.engineArch {
				t.Errorf("%s: package %+v, want %s %s", p.name, pkg, p.formats[j], p.engineArch)
			}
		}
		if ins.Token == "" || ins.ServerURL == "" {
			t.Errorf("%s: no way to enroll: %+v", p.name, ins)
		}
	}
}

// An install that was reported as done but left no agent behind (it was
// removed, or never came up) does not stay "done" for good.
func TestAnInstallThatSucceededButLeftNoAgentIsQueuedAgain(t *testing.T) {
	f := newInstall(t)
	ctx := f.ctx
	if err := f.svc.SetAutoInstall(ctx, f.admin.Actor, f.acme, true); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.SweepInstalls(ctx); err != nil {
		t.Fatal(err)
	}
	p := f.beat(f.win, &agentproto.EasyPatchInstallStatus{})
	f.beat(f.win, &agentproto.EasyPatchInstallStatus{Last: &agentproto.EasyPatchInstallReport{ID: p.ID, OK: true}})
	if r := f.install(f.win); r.state != InstallSucceeded {
		t.Fatalf("succeeded: %+v", r)
	}
	// The agent shows up as it should: nothing more happens.
	if n, _ := f.svc.SweepInstalls(ctx); n != 0 {
		t.Fatalf("queued at once: %d", n)
	}
	// An hour on, the device still reports no agent: the install waits again.
	f.exec(`UPDATE easypatch_installs SET finished_at = now() - interval '61 minutes' WHERE device_id = $1`, f.win)
	if n, err := f.svc.SweepInstalls(ctx); err != nil || n != 1 {
		t.Fatalf("not queued again: %d %v", n, err)
	}
	if r := f.install(f.win); r.state != InstallWaiting || r.attempts != 0 || !r.automatic {
		t.Fatalf("again: %+v", r)
	}
	// With the agent there, it is left alone.
	p = f.beat(f.win, &agentproto.EasyPatchInstallStatus{})
	f.beat(f.win, &agentproto.EasyPatchInstallStatus{Last: &agentproto.EasyPatchInstallReport{ID: p.ID, OK: true}})
	f.exec(`UPDATE easypatch_installs SET finished_at = now() - interval '61 minutes' WHERE device_id = $1`, f.win)
	f.report(f.win, "", &agentproto.EasyPatchAgent{Version: "1.9.0", Status: "Active", ServerURL: "https://patch.example.com"})
	if n, _ := f.svc.SweepInstalls(ctx); n != 0 {
		t.Fatalf("queued with an agent present: %d", n)
	}
}

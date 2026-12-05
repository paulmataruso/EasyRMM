//go:build integration

package jobs

import (
	"crypto/rand"
	"encoding/json"
	"io"
	"log/slog"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// WP-F: the framework fields Invalidates, Wait and Quick, through the real
// service and database.

const fwResult = `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"name":"x","passwordSeen":false},"error":null}` + "\n"

func fwFixture(t *testing.T) *fixture {
	t.Helper()
	f := newFixture(t)
	read := func(name string) winmod.Action {
		return winmodTestAction(name, func(a *winmod.Action) { a.Permission, a.Freshness = rbac.PermDefenderView, time.Hour })
	}
	native := func(name string, mut func(*winmod.Action)) winmod.Action {
		a := winmod.Action{
			Module: modules.Defender, Name: name, Label: "Test " + name, Version: 1, Native: "test." + name[len("defender."):],
			Permission: rbac.PermDefenderManage, Timeout: 20, Keep: time.Hour, Decode: winmod.Typed[winmodTestData](),
			Params: []winmod.Param{{Name: "name", Type: winmod.Name, Required: true, Max: 40}},
		}
		mut(&a)
		return a
	}
	cat, err := winmod.NewCatalog(
		read("defender.fw_a"), read("defender.fw_b"),
		winmodTestAction("defender.fw_change_some", func(a *winmod.Action) { a.Changes, a.Invalidates = true, []string{"defender.fw_a"} }),
		winmodTestAction("defender.fw_change_all", func(a *winmod.Action) { a.Changes = true }),
		native("defender.fw_quick", func(a *winmod.Action) { a.Quick, a.Wait = true, 15*time.Second }),
		native("defender.fw_secret", func(a *winmod.Action) {
			a.Quick, a.Wait = true, 20*time.Minute
			a.Params = append(a.Params, winmod.Param{Name: "text", Type: winmod.Text, Required: true, Min: 1, Max: 64, Secret: true})
		}),
	)
	if err != nil {
		t.Fatal(err)
	}
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: raw})
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	f.svc.SetWinmod(cat, modules.New(f.db, audit.New(f.db, time.Now), log), sealer)
	return f
}

// fwRun runs an action on the device and finishes it with a good result.
func (f *fixture) fwRun(dev uuid.UUID, c access.Caller, action string) {
	f.t.Helper()
	run, err := f.svc.RunWinmod(f.ctx, c, WinmodInput{DeviceID: dev, Action: action, Params: json.RawMessage(`{"name":"x"}`)})
	if err != nil {
		f.t.Fatal(err)
	}
	if st, err := f.svc.Start(f.ctx, dev, run.RunID); err != nil || !st.Proceed {
		f.t.Fatal(st, err)
	}
	if err := f.svc.Result(f.ctx, dev, run.RunID, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: fwResult}); err != nil {
		f.t.Fatal(err)
	}
}

func TestWinmodInvalidatesDropsOnlyTheListedSnapshots(t *testing.T) {
	f := fwFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	dev := f.winmodDevice("HQ-LNX", "linux")
	have := func(action string) bool {
		return f.count(`SELECT count(*) FROM windows_module_snapshots WHERE device_id = $1 AND action = $2`, dev, action) == 1
	}
	fill := func() {
		f.fwRun(dev, admin, "defender.fw_a")
		f.fwRun(dev, admin, "defender.fw_b")
		if !have("defender.fw_a") || !have("defender.fw_b") {
			t.Fatal("the reads left no snapshots")
		}
	}
	fill()
	f.fwRun(dev, admin, "defender.fw_change_some")
	if have("defender.fw_a") || !have("defender.fw_b") {
		t.Errorf("Invalidates: fw_a kept=%v, fw_b kept=%v; want only fw_a dropped", have("defender.fw_a"), have("defender.fw_b"))
	}
	fill()
	f.fwRun(dev, admin, "defender.fw_change_all")
	if have("defender.fw_a") || have("defender.fw_b") {
		t.Error("a change without Invalidates must drop every snapshot of the module")
	}
}

func TestWinmodWaitSetsTheExpiryAndSecretsCapIt(t *testing.T) {
	f := fwFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	win := f.winmodDevice("HQ-WIN", "windows")
	lnx := f.winmodDevice("HQ-LNX", "linux")
	laneAccepts := []string{agentproto.CapJobParams, agentproto.CapJobNative, agentproto.CapJobNativeLane}
	if _, err := f.svc.Poll(f.ctx, win, laneAccepts); err != nil {
		t.Fatal(err)
	}
	within := func(name string, got time.Time, want time.Duration) {
		t.Helper()
		if d := time.Until(got) - want; d > 5*time.Second || d < -5*time.Second {
			t.Errorf("%s: expires in %v, want about %v", name, time.Until(got), want)
		}
	}
	run, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: win, Action: "defender.fw_quick", Params: json.RawMessage(`{"name":"x"}`)})
	if err != nil {
		t.Fatal(err)
	}
	within("Wait 15s", run.ExpiresAt, 15*time.Second)
	run, err = f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: lnx, Action: "defender.fw_a", Params: json.RawMessage(`{"name":"x"}`)})
	if err != nil {
		t.Fatal(err)
	}
	within("no Wait", run.ExpiresAt, winmod.MaxWait)
	// A Wait longer than the secret's life is cut to it.
	run, err = f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: win, Action: "defender.fw_secret", Params: json.RawMessage(`{"name":"x","text":"abc"}`)})
	if err != nil {
		t.Fatal(err)
	}
	within("secret", run.ExpiresAt, winmod.SecretWait)
	// A run whose Wait has passed is not sent.
	f.exec(`UPDATE job_runs SET expires_at = now() - interval '1 second' WHERE device_id = $1`, win)
	resp, err := f.svc.Poll(f.ctx, win, laneAccepts)
	if err != nil {
		t.Fatal(err)
	}
	if len(resp.Jobs) != 0 {
		t.Errorf("%d expired runs were sent", len(resp.Jobs))
	}
}

func TestWinmodQuickNativeJobCarriesTheLaneAndTheSecret(t *testing.T) {
	f := fwFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	win := f.winmodDevice("HQ-WIN", "windows")
	laneAccepts := []string{agentproto.CapJobParams, agentproto.CapJobNative, agentproto.CapJobNativeLane}
	if _, err := f.svc.Poll(f.ctx, win, laneAccepts); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: win, Action: "defender.fw_secret", Params: json.RawMessage(`{"name":"x","text":"tr0ub4dor&3"}`)}); err != nil {
		t.Fatal(err)
	}
	resp, err := f.svc.Poll(f.ctx, win, laneAccepts)
	if err != nil || len(resp.Jobs) != 1 {
		t.Fatalf("%d jobs, %v", len(resp.Jobs), err)
	}
	p, err := agentproto.VerifyJob(f.key, resp.Jobs[0], win.String(), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	if p.Shell != agentproto.ShellNative || p.Lane != agentproto.LaneQuick {
		t.Errorf("shell %q lane %q", p.Shell, p.Lane)
	}
	var params map[string]any
	if err := json.Unmarshal(p.Params, &params); err != nil || params["text"] != "tr0ub4dor&3" || params["name"] != "x" {
		t.Errorf("the secret did not reach the native job: %s (%v)", p.Params, err)
	}
}

// An agent that predates the native quick lane refuses the payload, so a Quick
// action is not created for it.
func TestWinmodQuickActionIsRefusedForAnAgentWithoutTheNativeLane(t *testing.T) {
	f := fwFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	old := f.winmodDevice("HQ-OLD", "windows")
	if _, err := f.svc.Poll(f.ctx, old, []string{agentproto.CapJobParams, agentproto.CapJobNative}); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: old, Action: "defender.fw_quick", Params: json.RawMessage(`{"name":"x"}`)}); err == nil {
		t.Error("a quick action was created for an agent without the native lane")
	}
}

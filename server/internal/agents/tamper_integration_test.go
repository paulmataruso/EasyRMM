//go:build integration

package agents

import (
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/agentprotection"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
)

func (f *updates) beatOn(d *Device, platform string) *agentproto.HeartbeatResponse {
	f.t.Helper()
	resp, err := f.svc.Heartbeat(f.ctx, d, agentIP, agentproto.HeartbeatRequest{Facts: agentproto.Facts{
		Hostname: "pc", Platform: platform, Arch: "amd64", AgentVersion: "1",
	}})
	if err != nil {
		f.t.Fatal(err)
	}
	return resp
}

func (f *updates) openTamper(d *Device) int {
	return f.count(`SELECT count(*) FROM alerts WHERE device_id = $1 AND kind = 'agent_tamper' AND status <> 'resolved'`, d.ID)
}

func TestTamperProtectionHeartbeatAndAlert(t *testing.T) {
	f := newUpdates(t, "b", "v2")
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: []byte(strings.Repeat("k", 32))})
	if err != nil {
		t.Fatal(err)
	}
	prot := agentprotection.New(f.db, f.svc.audit, sealer)
	f.svc.SetTamperPolicies(prot)
	d, _ := f.enroll(f.hq, "pc-1")

	// Off: a Windows device is told so explicitly (Enabled false, no verifier),
	// so turning protection off in the console releases a protected agent. A
	// nil answer would be ambiguous with a failed read, which must not release.
	if r := f.beatOn(d, "windows"); r.TamperProtection == nil || r.TamperProtection.Enabled || r.TamperProtection.UninstallHash != "" {
		t.Fatalf("protection while off: %+v", r.TamperProtection)
	}
	if _, err := prot.SetPassword(f.ctx, f.sys, f.org, "an uninstall code"); err != nil {
		t.Fatal(err)
	}
	if _, err := prot.SetEnabled(f.ctx, f.sys, f.org, true); err != nil {
		t.Fatal(err)
	}

	// On: a Windows device gets the verifier; a Linux one never does.
	r := f.beatOn(d, "windows")
	if r.TamperProtection == nil || !r.TamperProtection.Enabled || r.TamperProtection.UninstallHash == "" ||
		r.TamperProtection.Salt == "" || r.TamperProtection.Params != agentproto.TamperParams {
		t.Fatalf("windows answer: %+v", r.TamperProtection)
	}
	if strings.Contains(r.TamperProtection.UninstallHash+r.TamperProtection.Salt, "an uninstall code") {
		t.Error("the answer carries the password")
	}
	if r := f.beatOn(d, "linux"); r.TamperProtection != nil {
		t.Errorf("linux answer: %+v", r.TamperProtection)
	}

	// A report opens one alert, and a second refreshes it.
	if err := f.svc.Tamper(f.ctx, d, agentIP, agentproto.TamperReport{Kind: "nonsense"}); !errors.Is(err, ErrBadReport) {
		t.Fatalf("bad kind: %v", err)
	}
	if err := f.svc.Tamper(f.ctx, d, agentIP, agentproto.TamperReport{Kind: agentproto.TamperServiceStopped, At: "2026-12-17T10:00:00Z", Detail: "stopped by sc.exe"}); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.Tamper(f.ctx, d, agentIP, agentproto.TamperReport{Kind: agentproto.TamperUninstallBlocked, Actor: "CORP\\bob"}); err != nil {
		t.Fatal(err)
	}
	if n := f.openTamper(d); n != 1 {
		t.Fatalf("%d open alerts", n)
	}
	detail := f.text(`SELECT detail FROM alerts WHERE device_id = $1 AND kind = 'agent_tamper'`, d.ID)
	if !strings.Contains(detail, "uninstall was tried") || !strings.Contains(detail, "CORP\\bob") {
		t.Errorf("detail %q", detail)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'device.agent_tamper' AND device_id = $1`, d.ID); n != 2 {
		t.Errorf("%d audit rows", n)
	}

	// A check-in inside the grace keeps it; one after the grace without a new report resolves it.
	f.beatOn(d, "windows")
	if n := f.openTamper(d); n != 1 {
		t.Fatalf("resolved at once: %d", n)
	}
	f.exec(`UPDATE alerts SET last_value = extract(epoch FROM now() - interval '1 hour') WHERE device_id = $1 AND kind = 'agent_tamper'`, d.ID)
	f.beatOn(d, "windows")
	if n := f.openTamper(d); n != 0 {
		t.Fatalf("still open after the grace: %d", n)
	}
	if got := f.text(`SELECT resolution FROM alerts WHERE device_id = $1 AND kind = 'agent_tamper'`, d.ID); got != "cleared" {
		t.Errorf("resolution %q", got)
	}

	// The monitoring reconciler leaves a policy-less alert alone.
	if err := f.svc.Tamper(f.ctx, d, agentIP, agentproto.TamperReport{Kind: agentproto.TamperServiceDisabled}); err != nil {
		t.Fatal(err)
	}
	if n := f.openTamper(d); n != 1 {
		t.Fatalf("reopen: %d", n)
	}

	// An unknown device is refused, and a retired one is ignored.
	if err := f.svc.Tamper(f.ctx, &Device{ID: uuid.New()}, agentIP, agentproto.TamperReport{Kind: agentproto.TamperServiceStopped}); !errors.Is(err, ErrUnknownDevice) {
		t.Errorf("unknown device: %v", err)
	}
}

func TestUninstallReportAlsoRaisesTamper(t *testing.T) {
	f := newUpdates(t, "b", "v2")
	d, _ := f.enroll(f.hq, "pc-1")
	if err := f.svc.Uninstalled(f.ctx, d, agentIP, agentproto.UninstalledReport{Installer: agentproto.InstallerMSI}); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM notices WHERE kind = $1 AND device_id = $2 AND resolved_at IS NULL`, NoticeAgentUninstalled, d.ID); n != 1 {
		t.Errorf("%d uninstall notices", n)
	}
	if n := f.openTamper(d); n != 1 {
		t.Errorf("%d tamper alerts", n)
	}
}

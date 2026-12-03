//go:build integration

package recovery

import (
	"crypto/ed25519"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
)

// Repair installs a missing EasyPatch agent, as a step of the same repair
// (ADR-0098).

// bare is a device whose EasyRMM agent checks in and that has no EasyPatch
// agent: it reported its inventory without one.
func (p *patched) bare(name string) uuid.UUID {
	p.t.Helper()
	d := p.device(name)
	p.exec(`UPDATE devices SET agent_arch = 'amd64', agent_online_until = now() + interval '1 hour' WHERE id = $1`, d)
	p.exec(`INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64), '{}'::jsonb)`, d)
	return d
}

func TestRepairInstallsAMissingPatchingAgent(t *testing.T) {
	p := newPatched(t)
	_, priv, _ := ed25519.GenerateKey(nil)
	p.patch.SetSigner(jobkeys.Static(priv))
	p.exec(`UPDATE easypatch_organizations SET auto_install = false WHERE organization_id = $1`, p.acme)
	d := p.bare("pc")

	plan, err := p.svc.Plan(p.ctx, p.tech, d)
	if err != nil || !plan.InstallPatching || plan.Refusal != "" || !strings.Contains(plan.Summary, "EasyPatch agent is missing") {
		t.Fatalf("plan: %+v %v", plan, err)
	}
	// Someone who may not manage patching cannot press it.
	if _, err := p.svc.RepairDevice(p.ctx, p.reader, d); err == nil {
		t.Fatal("a read-only user pressed Repair")
	}
	o, err := p.press(d)
	if err != nil {
		t.Fatal(err)
	}
	if o.Patching == nil || !o.Patching.OK || o.Patching.Action != "install" || len(o.Repairs) != 0 {
		t.Fatalf("outcome: %+v", o)
	}
	if p.count(`SELECT count(*) FROM easypatch_installs WHERE device_id = $1 AND state = 'waiting'`, d) != 1 {
		t.Fatal("no install waits for the device")
	}
	// Pressing it again says the install is under way instead of starting another.
	plan, _ = p.svc.Plan(p.ctx, p.tech, d)
	if plan.InstallPatching || plan.Refusal != RefuseRunning {
		t.Fatalf("plan while installing: %+v", plan)
	}
	// The plan is audited with what the step did.
	if p.count(`SELECT count(*) FROM audit_log WHERE action = 'device.repair_plan' AND device_id = $1`, d) != 1 {
		t.Fatal("the plan was not audited")
	}
}

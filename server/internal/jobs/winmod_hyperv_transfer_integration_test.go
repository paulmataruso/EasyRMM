//go:build integration

package jobs

import (
	"encoding/json"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

const (
	txCk = "b1ff204a-031a-4097-8b66-7d5b4533771d"
)

// The transfer's five actions through the real winmod path (ADR-0099 section 4, work package WP-T): who may run them, the typed VM name of tier 2,
// the operation record and the same operation ID refused the second time, the space reserved by drive letter, and the audit row of each.
func TestWinmodHyperVTransfer(t *testing.T) {
	f := lifecycleFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	// The operation gate refuses a host whose agent is too old: this one is current and has said what it accepts.
	f.exec(`UPDATE devices SET agent_version = $2 WHERE id = $1`, dev, hvAgent)
	if _, err := f.svc.Poll(f.ctx, dev, []string{agentproto.CapJobPwsh, agentproto.CapJobParams}); err != nil {
		t.Fatal(err)
	}
	run := func(c access.Caller, action, p, confirm string) (*WinmodRun, error) {
		return f.svc.RunWinmod(f.ctx, c, WinmodInput{DeviceID: dev, Action: action, Params: json.RawMessage(p), Confirm: confirm})
	}
	op := func() string { return uuid.NewString() }

	exportP := func(o string) string {
		return `{"vmId":"` + uuid.NewString() + `","vmName":"web-1","path":"D:\\Export","sizeMb":2048,"opId":"` + o + `"}`
	}
	cases := map[string]string{
		"hyperv.vm_export":         exportP(op()),
		"hyperv.checkpoint_export": `{"vmId":"` + uuid.NewString() + `","vmName":"web-1","checkpointId":"` + txCk + `","path":"D:\\Export","opId":"` + op() + `"}`,
		"hyperv.import_check":      `{"path":"D:\\Export\\web-1","opId":"` + op() + `"}`,
	}
	// Manage is needed: a Technician (operate only) is refused for each, and no job is made.
	before := f.count(`SELECT count(*) FROM jobs`)
	for a, p := range cases {
		_, err := run(tech, a, p, "")
		fieldErr(t, err, "deviceIds", "cannot")
	}
	if f.count(`SELECT count(*) FROM jobs`) != before {
		t.Error("a refused request left a job")
	}
	// Tier 1 and tier 0: a Site Administrator runs them without a confirmation, and each leaves an operation record and an audit row.
	for a, p := range cases {
		if _, err := run(siteAdmin, a, p, ""); err != nil {
			t.Errorf("%s: %v", a, err)
		}
		if f.count(`SELECT count(*) FROM audit_log WHERE action = $1`, "winmod."+a) < 1 {
			t.Errorf("%s left no audit row", a)
		}
	}
	if n := f.count(`SELECT count(*) FROM hyperv_operations`); n != len(cases) {
		t.Errorf("%d operation records, want %d", n, len(cases))
	}
	// The same operation ID is never started twice.
	o := op()
	same := `{"vmId":"` + uuid.NewString() + `","vmName":"web-1","path":"D:\\Export","sizeMb":2048,"opId":"` + o + `"}`
	if _, err := run(siteAdmin, "hyperv.vm_export", same, ""); err != nil {
		t.Fatal(err)
	}
	_, err := run(siteAdmin, "hyperv.vm_export", same, "")
	if e, ok := apperr.As(err); !ok || e.Code != "operation_exists" {
		t.Errorf("the same operation ID: %v", err)
	}
	// A request without an operation ID, or one that names a server-only parameter, is refused.
	if _, err := run(siteAdmin, "hyperv.vm_export", `{"vmId":"`+uuid.NewString()+`","vmName":"web-1","path":"D:\\Export"}`, ""); err == nil {
		t.Error("a request without an operation ID was accepted")
	}
	if _, err := run(siteAdmin, "hyperv.vm_export", `{"vmId":"`+uuid.NewString()+`","vmName":"web-1","path":"D:\\Export","opId":"`+op()+`","_reserved":{"d":1}}`, ""); err == nil {
		t.Error("a caller-sent _reserved was accepted")
	}

	// Tier 2: the VM's name is typed.
	imp := `{"path":"D:\\Export\\web-1","vmName":"web-1","mode":"newId","opId":"` + op() + `"}`
	mv := `{"vmId":"` + uuid.NewString() + `","vmName":"web-1","path":"E:\\VMs\\web-1","sizeMb":4096,"opId":"` + op() + `"}`
	for a, p := range map[string]string{"hyperv.vm_import": imp, "hyperv.vm_move_storage": mv} {
		for _, c := range []string{"", a, a + ":HV-HOST", a + ":other"} {
			_, err := run(siteAdmin, a, p, c)
			fieldErr(t, err, "confirm", a+":web-1")
		}
		if _, err := run(siteAdmin, a, p, a+":web-1"); err != nil {
			t.Errorf("%s with the VM's name: %v", a, err)
		}
		if f.count(`SELECT count(*) FROM audit_log WHERE action = $1`, "winmod."+a) < 1 {
			t.Errorf("%s left no audit row", a)
		}
	}
	// A move reserves its size on the destination's drive letter; the next operation on that drive is told.
	r, err := run(siteAdmin, "hyperv.vm_export", `{"vmId":"`+uuid.NewString()+`","vmName":"web-1","path":"E:\\Other","sizeMb":1,"opId":"`+op()+`"}`, "")
	if err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM jobs WHERE id = $1 AND (params->'_reserved'->>'e')::bigint = 4294967296`, r.JobID) != 1 {
		t.Error("the second operation was not told what the move reserved on drive e")
	}
}

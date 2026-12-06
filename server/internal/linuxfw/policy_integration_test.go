//go:build integration

package linuxfw

import (
	"fmt"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/fwpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// policyResult is a policy job's output line.
func policyResult(action string, ok bool, code, errText string, policy, change string) string {
	if policy == "" {
		policy = "null"
	}
	if change == "" {
		change = "null"
	}
	return result(fmt.Sprintf(`{"action":%q,"ok":%t,"error":%q,"code":%q,"message":"","backend":"nftables","layer":"nftables","active":true,"version":"nft",`+
		`"available":["nftables"],"persistent":null,"note":"","policy":%s,"change":%s}`, action, ok, errText, code, policy, change))
}

func changeJSON(op uuid.UUID, state string) string {
	return fmt.Sprintf(`{"opId":%q,"state":%q,"deadline":%q,"detail":""}`, op, state, time.Now().Add(10*time.Minute).UTC().Format(time.RFC3339))
}

func (f *fixture) changeStatus(op uuid.UUID) string {
	return f.str(`SELECT status FROM device_changes WHERE id = $1`, op)
}

func TestPolicyWizardThroughTheServer(t *testing.T) {
	f := newFixture(t)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	ch := changes.New(f.db, f.jobs, audit.New(f.db, time.Now), log)
	pol := fwpolicy.New(f.db, ch)
	f.svc.RegisterChanges(ch)
	f.svc.RegisterPolicy(ch, pol)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	lnx := f.device(f.hq, "HQ-LNX", "linux")

	// With no SSH port known, the wizard asks the computer and answers ports_unknown; it never guesses 22.
	spec := fwpolicy.Spec{OpID: uuid.New(), Services: []fwpolicy.Allow{{ID: "ssh", From: "any"}}, Management: []string{"10.20.0.0/24"}, VirtualNetworks: true}
	_, err := pol.Preview(f.ctx, admin, lnx, spec)
	if e, ok := apperr.As(err); !ok || e.Code != "ports_unknown" {
		t.Fatalf("preview without ports: %v", err)
	}
	f.finish(admin, f.lastJob(), lnx, policyResult(ActionPolicyPorts, true, "", "", `{"sshPorts":["22","2222"]}`, ""))
	if got := f.str(`SELECT ssh_ports::text FROM linux_firewall_snapshots WHERE device_id = $1`, lnx); got != `["22", "2222"]` {
		t.Fatalf("stored ports %s", got)
	}
	// A bad port list is refused and stores nothing.
	f.exec(`UPDATE linux_firewall_snapshots SET ssh_ports = '[]' WHERE device_id = $1`, lnx)
	spec.OpID = uuid.New()
	if _, err := pol.Preview(f.ctx, admin, lnx, spec); err == nil {
		t.Fatal("preview with the ports forgotten")
	}
	bad := f.finish(admin, f.lastJob(), lnx, policyResult(ActionPolicyPorts, true, "", "", `{"sshPorts":["22","99999"]}`, ""))
	if st, _ := f.runStatus(bad); st == "succeeded" {
		t.Error("a port 99999 was stored")
	}
	if got := f.str(`SELECT ssh_ports::text FROM linux_firewall_snapshots WHERE device_id = $1`, lnx); got != `[]` {
		t.Fatalf("ports after a bad report: %s", got)
	}
	if _, err := pol.Preview(f.ctx, admin, lnx, spec); err == nil {
		t.Fatal("preview with the ports forgotten")
	}
	f.finish(admin, f.lastJob(), lnx, policyResult(ActionPolicyPorts, true, "", "", `{"sshPorts":["22","2222"]}`, ""))

	// Preview: the job carries the host's real ports, and its result is stored as the preview.
	pv, err := pol.Preview(f.ctx, admin, lnx, spec)
	if err != nil {
		t.Fatal(err)
	}
	f.finish(admin, pv.Job, lnx, policyResult(ActionPolicyPreview, true, "", "",
		`{"refusals":[],"unparsed":[],"existingAllows":[],"bridges":[],"sessions":[]}`, ""))
	if got := f.changeStatus(spec.OpID); got != "previewed" {
		t.Fatalf("the preview is %q", got)
	}

	// Apply: a host that refuses closes the change as refused.
	if _, err := pol.Apply(f.ctx, admin, lnx, spec.OpID, pv.SpecSha, "wrong name"); err == nil {
		t.Error("apply without the computer's name")
	}
	job, err := pol.Apply(f.ctx, admin, lnx, spec.OpID, pv.SpecSha, "HQ-LNX")
	if err != nil {
		t.Fatal(err)
	}
	if got := f.changeStatus(spec.OpID); got != "armed" {
		t.Fatalf("the change is %q once the apply job exists", got)
	}
	// One open change per computer: a second apply, and any write of the module, is refused.
	if _, err := f.svc.Start(f.ctx, admin, lnx, Params{Action: ActionRuleAdd, Rule: &Rule{Action: "allow", Protocol: "tcp", Port: "80"}}); err == nil ||
		!strings.Contains(err.Error(), "not yet kept") {
		t.Errorf("a rule while the change is open: %v", err)
	}
	f.finish(admin, job, lnx, policyResult(ActionPolicyApply, false, "no_way_in", "No way in is left.", "", ""))
	if got := f.changeStatus(spec.OpID); got != "refused" {
		t.Fatalf("a refused apply left the change %q", got)
	}

	// A second operation: armed by the host, then kept by a person.
	spec2 := spec
	spec2.OpID = uuid.New()
	pv2, err := pol.Preview(f.ctx, admin, lnx, spec2)
	if err != nil {
		t.Fatal(err)
	}
	f.finish(admin, pv2.Job, lnx, policyResult(ActionPolicyPreview, true, "", "", `{"refusals":[],"unparsed":[],"existingAllows":[],"bridges":[],"sessions":[]}`, ""))
	job, err = pol.Apply(f.ctx, admin, lnx, spec2.OpID, pv2.SpecSha, "hq-lnx")
	if err != nil {
		t.Fatal(err)
	}
	f.finish(admin, job, lnx, policyResult(ActionPolicyApply, true, "", "", "", changeJSON(spec2.OpID, "armed")))
	if got := f.changeStatus(spec2.OpID); got != "armed" {
		t.Fatalf("after the host armed it: %q", got)
	}
	if deadline := f.str(`SELECT coalesce(host_deadline::text, '') FROM device_changes WHERE id = $1`, spec2.OpID); deadline == "" {
		t.Error("the host's deadline was not stored")
	}
	_, keep, err := ch.Keep(f.ctx, admin, lnx, spec2.OpID)
	if err != nil || keep == nil {
		t.Fatalf("keep: %v", err)
	}
	f.finish(admin, keep, lnx, policyResult(ActionPolicyKeep, true, "", "", "", changeJSON(spec2.OpID, "kept")))
	if got := f.changeStatus(spec2.OpID); got != "kept" {
		t.Fatalf("after the keep: %q", got)
	}

	// Undo is a change of its own; keeping it marks the policy undone.
	undo, err := pol.Undo(f.ctx, admin, lnx, "HQ-LNX")
	if err != nil {
		t.Fatal(err)
	}
	undoOp := uuid.MustParse(f.str(`SELECT id::text FROM device_changes WHERE module = $1 AND status = 'armed'`, ModulePolicyUndo))
	f.finish(admin, undo, lnx, policyResult(ActionPolicyUndo, true, "", "", "", changeJSON(undoOp, "armed")))
	_, keepUndo, err := ch.Keep(f.ctx, admin, lnx, undoOp)
	if err != nil || keepUndo == nil {
		t.Fatalf("keep the undo: %v", err)
	}
	f.finish(admin, keepUndo, lnx, policyResult(ActionPolicyKeep, true, "", "", "", changeJSON(undoOp, "kept")))
	if got := f.changeStatus(spec2.OpID); got != "undone" {
		t.Errorf("the policy that was taken away is %q", got)
	}
	if got := f.changeStatus(undoOp); got != "kept" {
		t.Errorf("the undo is %q", got)
	}

	// A host that reports a change it was not asked about, or none at all, fails the run.
	spec3 := spec
	spec3.OpID = uuid.New()
	pv3, _ := pol.Preview(f.ctx, admin, lnx, spec3)
	f.finish(admin, pv3.Job, lnx, policyResult(ActionPolicyPreview, true, "", "", `{"refusals":[],"unparsed":[],"existingAllows":[],"bridges":[],"sessions":[]}`, ""))
	job, err = pol.Apply(f.ctx, admin, lnx, spec3.OpID, pv3.SpecSha, "HQ-LNX")
	if err != nil {
		t.Fatal(err)
	}
	run3 := f.finish(admin, job, lnx, policyResult(ActionPolicyApply, true, "", "", "", ""))
	if st, _ := f.runStatus(run3); st == "succeeded" {
		t.Error("an apply that reported no change succeeded")
	}
}

// lastJob is the newest firewall job (the one a call just made).
func (f *fixture) lastJob() *jobs.Job {
	f.t.Helper()
	return &jobs.Job{ID: uuid.MustParse(f.str(`SELECT id::text FROM jobs WHERE kind = 'linux_firewall' ORDER BY created_at DESC, id DESC LIMIT 1`))}
}

//go:build integration

package jobs

import (
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// TestSelectionByTagAndPwshCounts: the devices of an organization that carry a tag resolve like any selection, with
// a bulk registry change running on them; and a PowerShell 7 script's counts name the agents that cannot run it.
func TestSelectionByTagAndPwshCounts(t *testing.T) {
	r := writeFixture(t)
	pc2 := r.device(r.hq, "PC-13", "windows")
	if _, err := r.svc.Poll(r.ctx, pc2, registryWriteAccepts); err != nil {
		t.Fatal(err)
	}
	pc3 := r.device(r.hq, "PC-14", "windows")
	if _, err := r.svc.Poll(r.ctx, pc3, registryWriteAccepts); err != nil {
		t.Fatal(err)
	}
	for _, d := range []uuid.UUID{r.pc, pc2, pc3} {
		r.exec(`INSERT INTO device_tags (device_id, organization_id, tag) VALUES ($1, $2, 'kiosk')`, d, r.acme)
	}
	sel := Selection{Kind: SelTag, ID: r.acme, Tag: "kiosk"}
	c, err := r.svc.PreviewTargets(r.ctx, r.tech, PreviewIn{Selection: &sel, Purpose: "registry"})
	if err != nil {
		t.Fatal(err)
	}
	if c.Selected != 3 || c.WillRun != 3 || c.Label != "Tag kiosk in Acme" || c.Tag != "kiosk" || len(c.Devices) != 3 {
		t.Fatalf("tag: %+v", c.TargetCounts)
	}
	unused, err := r.svc.PreviewTargets(r.ctx, r.tech, PreviewIn{Selection: &Selection{Kind: SelTag, ID: r.acme, Tag: "none"}, Purpose: "registry"})
	if err != nil || unused.Selected != 0 {
		t.Fatalf("an unused tag: %+v %v", unused, err)
	}
	for _, bad := range []Selection{{Kind: SelTag, ID: r.acme}, {Kind: SelSite, ID: r.hq, Tag: "kiosk"}} {
		if _, err := r.svc.PreviewTargets(r.ctx, r.tech, PreviewIn{Selection: &bad, Purpose: "registry"}); err == nil {
			t.Errorf("accepted %+v", bad)
		}
	}
	r.svc.SetStepUp(stepUpStub{})
	defer r.svc.SetStepUp(nil)
	run, err := r.svc.CreateRegistryBulkChange(r.ctx, r.tech, RegistryBulkInput{Selection: &sel, Hive: "HKLM", ConfirmCount: 3,
		Items: []RegistryItemIn{dwordItem([]string{"SOFTWARE", "Vendor", "App"}, "Level", 5)}})
	if err != nil {
		t.Fatal(err)
	}
	j, err := r.svc.GetJob(r.ctx, r.tech, run.JobID)
	if err != nil || j.Selection == nil || j.Selection.Kind != SelTag || j.Selection.Tag != "kiosk" || j.Selection.Label != "Tag kiosk in Acme" {
		t.Fatalf("the kept selection: %+v %v", j.Selection, err)
	}

	// A PowerShell 7 script: agents that have not listed job.pwsh are counted, with the reason.
	super := r.user("super@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: r.acme})
	sc, err := r.svc.CreateScript(r.ctx, super, ScriptInput{Name: "Seven", Shell: "pwsh", Body: "$PSVersionTable", OrganizationID: &r.acme})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.svc.Poll(r.ctx, pc2, []string{agentproto.CapJobPwsh}); err != nil {
		t.Fatal(err)
	}
	pc, err := r.svc.PreviewTargets(r.ctx, super, PreviewIn{Selection: &sel, Purpose: "script", ScriptID: sc.ID})
	if err != nil {
		t.Fatal(err)
	}
	if pc.WillRun != 1 || !strings.Contains(pc.Summary, "2 have an agent that cannot run PowerShell 7 scripts") {
		t.Fatalf("pwsh counts: %+v", pc.TargetCounts)
	}
}

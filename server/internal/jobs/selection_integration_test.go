//go:build integration

package jobs

import (
	"encoding/base64"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// TestJobTargetsBySelection: an organization, a site and a device group
// resolve, in the job's transaction, into the devices the caller can see and
// the job can run on; the others are left out and counted with the reason; the
// confirmed number must match; the selection is kept with the job; the
// registry change uses the same path.
func TestJobTargetsBySelection(t *testing.T) {
	r := writeFixture(t)
	pc2 := r.device(r.hq, "PC-13", "windows")
	if _, err := r.svc.Poll(r.ctx, pc2, registryWriteAccepts); err != nil {
		t.Fatal(err)
	}
	r.device(r.hq, "LX-1", "linux")
	r.device(r.hq, "NOAGENT", "")
	pcB := r.device(r.branch, "PC-B1", "windows")
	if _, err := r.svc.Poll(r.ctx, pcB, registryWriteAccepts); err != nil {
		t.Fatal(err)
	}
	group := r.id(`INSERT INTO device_groups (organization_id, site_id, name) VALUES ($1, $2, 'Front desk') RETURNING id`, r.acme, r.hq)
	r.exec(`UPDATE devices SET device_group_id = $1 WHERE id = ANY ($2)`, group, []uuid.UUID{r.pc, pc2})

	prev := func(sel Selection) *TargetCounts {
		t.Helper()
		c, err := r.svc.PreviewTargets(r.ctx, r.tech, PreviewIn{Selection: &sel, Purpose: "registry"})
		if err != nil {
			t.Fatal(err)
		}
		return c.TargetCounts
	}
	// The site: 4 devices at HQ; two Windows computers will run it.
	c := prev(Selection{Kind: SelSite, ID: r.hq})
	if c.Selected != 4 || c.WillRun != 2 || c.Label != "Site HQ" || len(c.LeftOut) != 2 {
		t.Fatalf("site: %+v", c)
	}
	for _, want := range []string{"4 devices: 2 will run it", "1 is not a Windows device", "1 has no agent"} {
		if !strings.Contains(c.Summary, want) {
			t.Errorf("summary lacks %q: %s", want, c.Summary)
		}
	}
	// The group, inside its site.
	if c := prev(Selection{Kind: SelGroup, ID: group}); c.Selected != 2 || c.WillRun != 2 || len(c.LeftOut) != 0 {
		t.Fatalf("group: %+v", c)
	}
	// The organization: a technician at HQ sees HQ's devices only.
	if c := prev(Selection{Kind: SelOrganization, ID: r.acme}); c.WillRun != 2 || c.Selected != 4 {
		t.Fatalf("org: %+v", c)
	}
	// An organization the caller cannot see, and an unknown kind.
	if _, err := r.svc.PreviewTargets(r.ctx, r.tech, PreviewIn{Selection: &Selection{Kind: SelOrganization, ID: r.globex}, Purpose: "registry"}); err == nil {
		t.Error("an organization the caller cannot see")
	}
	if _, err := r.svc.PreviewTargets(r.ctx, r.tech, PreviewIn{Selection: &Selection{Kind: "world", ID: r.acme}, Purpose: "registry"}); err == nil {
		t.Error("an unknown kind")
	}
	if _, err := r.svc.PreviewTargets(r.ctx, r.tech, PreviewIn{Selection: &Selection{Kind: SelSite, ID: r.hq}, Purpose: "nothing"}); err == nil {
		t.Error("an unknown purpose")
	}

	// Technician at HQ, read-only at the branch: the branch is counted by site.
	mixed := r.user("mixed@example.com",
		rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: r.acme, SiteID: r.hq},
		rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: r.acme, SiteID: r.branch})
	mp, err := r.svc.PreviewTargets(r.ctx, mixed, PreviewIn{Selection: &Selection{Kind: SelOrganization, ID: r.acme}, Purpose: "registry"})
	if err != nil {
		t.Fatal(err)
	}
	mc := mp.TargetCounts
	if mc.Selected != 5 || mc.WillRun != 2 || !strings.Contains(mc.Summary, "1 is at Branch, where you cannot change the registry") {
		t.Fatalf("mixed roles: %+v", mc)
	}

	// The registry change on a group: the typed number must match.
	r.svc.SetStepUp(stepUpStub{})
	defer r.svc.SetStepUp(nil)
	app := []string{"SOFTWARE", "Vendor", "App"}
	in := RegistryBulkInput{Selection: &Selection{Kind: SelGroup, ID: group}, Hive: "HKLM", ConfirmCount: 3,
		Items: []RegistryItemIn{dwordItem(app, "Level", 5)}}
	_, err = r.svc.CreateRegistryBulkChange(r.ctx, r.tech, in)
	if e, ok := apperr.As(err); !ok || e.Code != "selection_changed" {
		t.Fatalf("a wrong number: %v", err)
	}
	in.ConfirmCount = 2
	both := in
	both.DeviceIDs = []uuid.UUID{r.pc}
	_, err = r.svc.CreateRegistryBulkChange(r.ctx, r.tech, both)
	fieldErr(t, err, "deviceIds", "not both")
	run, err := r.svc.CreateRegistryBulkChange(r.ctx, r.tech, in)
	if err != nil {
		t.Fatal(err)
	}
	if run.Devices != 2 {
		t.Fatalf("%+v", run)
	}
	j, err := r.svc.GetJob(r.ctx, r.tech, run.JobID)
	if err != nil {
		t.Fatal(err)
	}
	if j.Selection == nil || j.Selection.Label != "Group Front desk" || j.Selection.Counts.WillRun != 2 {
		t.Fatalf("the kept selection: %+v", j.Selection)
	}
	// A device added to the group meanwhile changes the number: refused; run
	// again with the new number.
	pc3 := r.device(r.hq, "PC-14", "windows")
	if _, err := r.svc.Poll(r.ctx, pc3, registryWriteAccepts); err != nil {
		t.Fatal(err)
	}
	r.exec(`UPDATE devices SET device_group_id = $1 WHERE id = $2`, group, pc3)
	if _, err := r.svc.CancelJob(r.ctx, r.tech, run.JobID); err != nil {
		t.Fatal(err)
	}
	if _, err := r.svc.CreateRegistryBulkChange(r.ctx, r.tech, in); err == nil {
		t.Fatal("a selection that grew")
	}
	in.ConfirmCount = 3
	if _, err := r.svc.CreateRegistryBulkChange(r.ctx, r.tech, in); err != nil {
		t.Fatalf("run again with the new count: %v", err)
	}

	// A selection with no device left is refused.
	empty := r.id(`INSERT INTO device_groups (organization_id, site_id, name) VALUES ($1, $2, 'Empty') RETURNING id`, r.acme, r.hq)
	_, err = r.svc.CreateRegistryBulkChange(r.ctx, r.tech, RegistryBulkInput{Selection: &Selection{Kind: SelGroup, ID: empty}, Hive: "HKLM", ConfirmCount: 0,
		Items: []RegistryItemIn{dwordItem(app, "Level", 5)}})
	fieldErr(t, err, "selection", "No device")
}

// TestScriptJobBySelection: the general jobs path takes a selection too.
func TestScriptJobBySelection(t *testing.T) {
	f := newFixture(t)
	admin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.device(f.hq, "LX-A", "linux")
	f.device(f.branch, "LX-B", "linux")
	f.device(f.hq, "WIN-A", "windows")
	sc, err := f.svc.CreateScript(f.ctx, admin, ScriptInput{OrganizationID: &f.acme, Name: "Uptime", Shell: "bash", Body: "uptime"})
	if err != nil {
		t.Fatal(err)
	}
	org := Selection{Kind: SelOrganization, ID: f.acme}
	cp, err := f.svc.PreviewTargets(f.ctx, admin, PreviewIn{Selection: &org, Purpose: "script", ScriptID: sc.ID})
	if err != nil {
		t.Fatal(err)
	}
	c := cp.TargetCounts
	if c.Selected != 3 || c.WillRun != 2 {
		t.Fatalf("%+v", c)
	}
	j, err := f.svc.CreateJob(f.ctx, admin, JobInput{ScriptID: sc.ID, Selection: &org, ConfirmCount: 2})
	if err != nil {
		t.Fatal(err)
	}
	if j.Total != 2 {
		t.Fatalf("%d runs", j.Total)
	}
	site := Selection{Kind: SelSite, ID: f.hq}
	if _, err := f.svc.CreateJob(f.ctx, admin, JobInput{ScriptID: sc.ID, Selection: &site, ConfirmCount: 2}); err == nil {
		t.Fatal("the site has one Linux device, not 2")
	}
}

// TestBulkImportBySelection: one .reg file on every device of a site: the
// preview reads the file, the job stops at the first failure on each device,
// and the record is one registry.import per organization with no data.
func TestBulkImportBySelection(t *testing.T) {
	r := writeFixture(t)
	pc2 := r.device(r.hq, "PC-13", "windows")
	if _, err := r.svc.Poll(r.ctx, pc2, registryWriteAccepts); err != nil {
		t.Fatal(err)
	}
	r.svc.SetStepUp(stepUpStub{})
	defer r.svc.SetStepUp(nil)
	file := base64.StdEncoding.EncodeToString([]byte(importFile))
	site := &Selection{Kind: SelSite, ID: r.hq}

	p, err := r.svc.PreviewTargets(r.ctx, r.tech, PreviewIn{Selection: site, Purpose: "registry", File: file})
	if err != nil {
		t.Fatal(err)
	}
	if p.Import == nil || p.Import.Operations != 7 || p.Import.ValuesSet != 2 || p.WillRun != 2 || len(p.Import.Protected) != 0 {
		t.Fatalf("%+v %+v", p.Import, p.TargetCounts)
	}
	// A file alone is read without a selection; a bad one is refused.
	if p, err = r.svc.PreviewTargets(r.ctx, r.tech, PreviewIn{Purpose: "registry", File: file}); err != nil || p.Import == nil || p.TargetCounts != nil {
		t.Fatalf("%+v %v", p, err)
	}
	_, err = r.svc.PreviewTargets(r.ctx, r.tech, PreviewIn{Purpose: "registry", File: base64.StdEncoding.EncodeToString([]byte("nonsense"))})
	fieldErr(t, err, "file", "starts with")

	in := RegistryBulkInput{Selection: site, File: file, ConfirmCount: 2}
	bothInputs := in
	bothInputs.Items = []RegistryItemIn{dwordItem([]string{"SOFTWARE", "X"}, "A", 1)}
	_, err = r.svc.CreateRegistryBulkChange(r.ctx, r.tech, bothInputs)
	fieldErr(t, err, "file", "not both")
	run, err := r.svc.CreateRegistryBulkChange(r.ctx, r.tech, in)
	if err != nil {
		t.Fatal(err)
	}
	if run.Devices != 2 || run.Items != 7 {
		t.Fatalf("%+v", run)
	}
	got := r.deliver()
	inp, derr := agentproto.DecodeRegistryInput(got[0].Input)
	if derr != nil || !inp.StopOnError || len(inp.Items) != 7 {
		t.Fatalf("%+v %v", inp, derr)
	}
	d := r.str(`SELECT details::text FROM audit_log WHERE action = 'registry.import' AND details->>'bulk' = 'true'`)
	if !strings.Contains(d, `"deviceCount": 2`) || !strings.Contains(d, `"operation": "import"`) || strings.Contains(d, "hunter2-marker") {
		t.Errorf("the record: %s", d)
	}
}

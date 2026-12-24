//go:build integration

package trmmimport

import (
	"strconv"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// Computers picked one by one (ADR-0123, "Picked computers"): Warehouse (12)
// stays whole or not chosen, and computers of Main Office (11) and Head Office
// (21) are picked, each to a site chosen for it.

// connect begins an import with nothing chosen.
func (f *fx) connect() uuid.UUID {
	f.t.Helper()
	con, err := f.svc.Connect(f.ctx, f.super, ConnectInput{Address: fakeAddress}, fakeKey)
	if err != nil {
		f.t.Fatal(err)
	}
	return con.Import.ID
}

func (f *fx) choose(id uuid.UUID, in SiteChoice) *Import {
	f.t.Helper()
	imp, err := f.svc.ChooseSites(f.ctx, f.super, id, in, fakeKey)
	if err != nil {
		f.t.Fatal(err)
	}
	return imp
}

// hostAgent is the agent ID of a computer of a site, by host name.
func (f *fx) hostAgent(site int64, host string) string {
	f.t.Helper()
	list, err := f.svc.SiteComputers(f.ctx, f.super, f.connect(), site, fakeKey)
	if err != nil {
		f.t.Fatal(err)
	}
	for _, c := range list {
		if c.Hostname == host {
			return c.AgentID
		}
	}
	f.t.Fatalf("site %d has no %s", site, host)
	return ""
}

// drop removes a computer from a site of the fake TRMM.
func (f *fx) drop(site int64, agent string) {
	f.trmm.mu.Lock()
	defer f.trmm.mu.Unlock()
	var keep []map[string]any
	for _, a := range f.trmm.agents[site] {
		if a["agent_id"] != agent {
			keep = append(keep, a)
		}
	}
	f.trmm.agents[site] = keep
}

func picked(p *Plan, host string) *PlanPicked {
	for i := range p.Picked {
		if p.Picked[i].Hostname == host {
			return &p.Picked[i]
		}
	}
	return nil
}

func hostnames(list []SiteComputer) []string {
	out := []string{}
	for _, c := range list {
		out = append(out, c.Hostname)
	}
	return out
}

func TestSiteComputersAndChoosingThem(t *testing.T) {
	f := newFx(t)
	id := f.connect()
	list, err := f.svc.SiteComputers(f.ctx, f.super, id, 11, fakeKey)
	if err != nil {
		t.Fatal(err)
	}
	if len(list) != 6 {
		t.Errorf("computers %v", hostnames(list))
	}
	for i := 1; i < len(list); i++ {
		if strings.ToLower(list[i-1].Hostname) > strings.ToLower(list[i].Hostname) {
			t.Errorf("not sorted: %v", hostnames(list))
		}
	}
	if list[0].AgentID == "" || list[0].Status == "" || list[0].OperatingSystem == "" || list[0].LastSeen == nil {
		t.Errorf("a computer: %+v", list[0])
	}
	if _, err := f.svc.SiteComputers(f.ctx, f.super, id, 99, fakeKey); kindOf(err) != apperr.KindInvalid {
		t.Errorf("a site the key does not see: %v", err)
	}
	if _, err := f.svc.SiteComputers(f.ctx, f.admin, id, 11, fakeKey); kindOf(err) != apperr.KindForbidden {
		t.Errorf("an organization administrator: %v", err)
	}

	ws, srv := f.hostAgent(11, "WS-01"), f.hostAgent(11, "SRV-01")
	key := func(site int64, agents ...string) map[string][]string {
		return map[string][]string{strconv.FormatInt(site, 10): agents}
	}
	for name, in := range map[string]SiteChoice{
		"nothing":          {Computers: key(11)},
		"whole and picked": {SiteIDs: []int64{11}, Computers: key(11, ws)},
		"another site's":   {Computers: key(12, ws)},
		"unknown agent":    {Computers: key(11, agentID(999))},
		"not an agent ID":  {Computers: key(11, "x/../y")},
		"an unknown site":  {Computers: key(99, ws)},
		"not a site ID":    {Computers: map[string][]string{"011": {ws}}},
	} {
		if _, err := f.svc.ChooseSites(f.ctx, f.super, id, in, fakeKey); kindOf(err) != apperr.KindInvalid {
			t.Errorf("%s: %v", name, err)
		}
	}
	imp := f.choose(id, SiteChoice{SiteIDs: []int64{12}, Computers: map[string][]string{"11": {ws, srv, ws}, "21": {}}})
	if len(imp.Sites) != 2 || imp.Sites[0].ID != 11 || len(imp.Sites[0].Agents) != 2 || imp.Sites[1].Agents != nil {
		t.Errorf("sites %+v", imp.Sites)
	}
	// A computer picked before stays picked when TRMM no longer has it, and
	// no other that is not there can be added.
	f.drop(11, ws)
	imp = f.choose(id, SiteChoice{Computers: key(11, ws)})
	if len(imp.Sites) != 1 || len(imp.Sites[0].Agents) != 1 {
		t.Errorf("kept %+v", imp.Sites)
	}
}

func TestPickedComputersGoToChosenSites(t *testing.T) {
	f := newFx(t)
	other := f.org("Northwind")
	annex := f.site(other, "Annex")
	ws, srv, ws12 := f.hostAgent(11, "WS-01"), f.hostAgent(11, "SRV-01"), f.hostAgent(21, "WS-12")
	id := f.connect()
	f.choose(id, SiteChoice{Computers: map[string][]string{"11": {ws, srv}, "21": {ws12}}})

	before := f.written()
	plan := f.preview(id, PlanInput{})
	f.unchanged(before)
	if len(plan.Organizations) != 0 || len(plan.Picked) != 3 || plan.Counts.Computers != 0 || plan.PickedGone == nil {
		t.Fatalf("plan %+v", plan)
	}
	if p := plan.Picked[0]; p.Hostname != "SRV-01" || p.SiteID != nil || p.Sort != SortCanMove || p.TRMMSiteName != "Main Office" ||
		p.TRMMClientName != "Contoso" || p.ExpectedComputerID != nil || p.Fixed {
		t.Errorf("SRV-01 with no destination: %+v", p)
	}
	// Choices for a picked site, or its client, are not choices of this import.
	f.refused(id, PlanInput{Sites: map[string]string{"11": annex.String()}}, fieldSites, "is not chosen for this import")
	f.refused(id, PlanInput{Organizations: map[string]string{"1": other.String()}}, fieldOrganizations, "has no site chosen")
	f.refused(id, PlanInput{Computers: map[string]string{agentID(999): annex.String()}}, fieldComputers, "is not a computer picked")
	f.refused(id, PlanInput{Computers: map[string]string{ws: "x"}}, fieldComputers, "is not an EasyRMM ID")
	f.refused(id, PlanInput{Computers: map[string]string{ws: uuid.NewString()}}, fieldComputers, "is not in EasyRMM")

	// Without every destination nothing is imported.
	_, err := f.svc.Import(f.ctx, f.super, id, PlanInput{Computers: map[string]string{ws: annex.String()}}, fakeKey)
	if ae, ok := apperr.As(err); !ok || ae.Fields[fieldComputers] != "Choose where each computer goes: SRV-01, WS-12." {
		t.Errorf("an import without destinations: %v", err)
	}
	f.unchanged(before)

	in := PlanInput{Computers: map[string]string{ws: annex.String(), srv: f.mainOffice.String(), ws12: annex.String()}}
	plan = f.importNow(id, in)
	if len(plan.Organizations) != 0 || plan.Counts.Computers != 3 || plan.Counts.ComputersNew != 3 || plan.Counts.Already != 1 ||
		plan.Counts.SitesCreated+plan.Counts.OrganizationsCreated != 0 {
		t.Errorf("counts %+v", plan.Counts)
	}
	if p := picked(plan, "SRV-01"); p.SiteID == nil || *p.SiteID != f.mainOffice || p.Sort != SortAlready || p.DeviceID == nil || *p.DeviceID != f.srv {
		t.Errorf("SRV-01: %+v", p)
	}
	if p := picked(plan, "WS-01"); p.SiteName != "Annex" || p.OrganizationName != "Northwind" || *p.OrganizationID != other {
		t.Errorf("WS-01: %+v", p)
	}
	after := f.written()
	for _, tbl := range []string{"organizations", "sites"} {
		if after[tbl] != before[tbl] {
			t.Errorf("%s: %d, %d before", tbl, after[tbl], before[tbl])
		}
	}
	if n := f.count(`SELECT count(*) FROM trmm_links WHERE kind <> 'agent'`); n != 0 {
		t.Errorf("%d client or site links", n)
	}
	for agent, site := range in.Computers {
		if n := f.count(`SELECT count(*) FROM trmm_expected_computers e JOIN trmm_links l ON l.kind = 'agent' AND l.trmm_id = e.trmm_agent_id
			AND l.site_id = e.site_id WHERE e.trmm_agent_id = $1 AND e.site_id = $2`, agent, uuid.MustParse(site)); n != 1 {
			t.Errorf("%s is not in %s", agent, site)
		}
	}
	if got := f.text(`SELECT details->>'pickedComputers' FROM audit_log WHERE action = $1 ORDER BY occurred_at DESC LIMIT 1`, ActionImport); got != "3" {
		t.Errorf("audit: %s", got)
	}

	// An import again keeps where each computer went.
	plan = f.importNow(id, PlanInput{})
	if p := picked(plan, "WS-01"); p.SiteID == nil || *p.SiteID != annex || p.Change != ChangeUnchanged {
		t.Errorf("WS-01 again: %+v", p)
	}

	// A moved computer stays where it is.
	if p := picked(plan, "SRV-01"); !p.Fixed {
		t.Errorf("SRV-01 is moved: %+v", p)
	}
	f.refused(id, PlanInput{Computers: map[string]string{srv: annex.String()}}, fieldComputers, `was moved to the site "main office" already`)

	// Gone: only among the picked ones.
	f.drop(11, ws)
	plan = f.importNow(id, PlanInput{})
	if len(plan.PickedGone) != 1 || plan.PickedGone[0].Hostname != "WS-01" || plan.Counts.Gone != 1 || len(plan.Picked) != 2 {
		t.Errorf("gone %+v %+v", plan.PickedGone, plan.Counts)
	}
	if n := f.count(`SELECT count(*) FROM trmm_expected_computers WHERE gone_at IS NOT NULL`); n != 1 {
		t.Errorf("%d gone", n)
	}
}

// A whole site imported before and then picked: the unpicked computers are
// left as they are, are not listed, and still count at their site.
func TestPickingAfterAWholeImport(t *testing.T) {
	f := newFx(t)
	id := f.imported()
	ws := f.hostAgent(11, "WS-01")
	f.choose(id, SiteChoice{SiteIDs: []int64{12}, Computers: map[string][]string{"11": {ws}}})
	f.drop(11, f.hostAgent(11, "OLD-01"))
	plan := f.importNow(id, PlanInput{})
	if p := picked(plan, "WS-01"); p == nil || p.SiteID == nil || *p.SiteID != f.mainOffice || len(plan.PickedGone) != 0 {
		t.Fatalf("plan %+v", plan.Picked)
	}
	if n := f.count(`SELECT count(*) FROM trmm_expected_computers WHERE gone_at IS NOT NULL`); n != 0 {
		t.Errorf("%d unpicked computers gone", n)
	}
	pr, err := f.svc.GetProgress(f.ctx, f.super, id)
	if err != nil {
		t.Fatal(err)
	}
	seen := map[string]bool{}
	for _, s := range pr.Sites {
		for _, c := range s.Computers {
			seen[c.Hostname] = true
		}
	}
	if !seen["WS-01"] || !seen["WS-07"] || seen["MAC-01"] || seen["SRV-01"] || seen["WS-09"] {
		t.Errorf("progress lists %v", seen)
	}
	// An unpicked computer cannot be moved.
	_, err = f.svc.MoveConfirmation(f.ctx, f.super, id, []uuid.UUID{f.computer("LNX-01")})
	if kindOf(err) != apperr.KindInvalid {
		t.Errorf("moving an unpicked computer: %v", err)
	}
}

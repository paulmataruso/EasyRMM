//go:build integration

package trmmimport

import (
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// renamed gives the fixture's organization and site names TRMM does not use.
func renamed(t *testing.T) *fx {
	t.Helper()
	f := newFx(t)
	f.exec(`UPDATE organizations SET name = 'Contoso LLC' WHERE id = $1`, f.contoso)
	f.exec(`UPDATE sites SET name = 'HQ' WHERE id = $1`, f.mainOffice)
	return f
}

func (f *fx) joins() PlanInput {
	return PlanInput{
		Organizations: map[string]string{"1": f.contoso.String()},
		Sites:         map[string]string{"11": f.mainOffice.String()},
	}
}

func (f *fx) org(name string) uuid.UUID {
	f.t.Helper()
	return f.id(`INSERT INTO organizations (name, timezone) VALUES ($1, 'UTC') RETURNING id`, name)
}

func (f *fx) site(org uuid.UUID, name string) uuid.UUID {
	f.t.Helper()
	return f.id(`INSERT INTO sites (organization_id, name, timezone) VALUES ($1, $2, 'UTC') RETURNING id`, org, name)
}

func (f *fx) preview(id uuid.UUID, in PlanInput) *Plan {
	f.t.Helper()
	p, err := f.svc.Preview(f.ctx, f.super, id, in, fakeKey)
	if err != nil {
		f.t.Fatal(err)
	}
	return p
}

func (f *fx) importNow(id uuid.UUID, in PlanInput) *Plan {
	f.t.Helper()
	p, err := f.svc.Import(f.ctx, f.super, id, in, fakeKey)
	if err != nil {
		f.t.Fatal(err)
	}
	return p
}

// clientLinks is how many links a TRMM client has.
func (f *fx) clientLinks(trmm string) int {
	f.t.Helper()
	return f.count(`SELECT count(*) FROM trmm_links WHERE kind = 'client' AND trmm_id = $1`, trmm)
}

// written counts what a preview must leave as it was.
func (f *fx) written() map[string]int {
	f.t.Helper()
	m := map[string]int{}
	for _, tbl := range []string{"organizations", "sites", "devices", "trmm_links", "trmm_expected_computers"} {
		m[tbl] = f.count(`SELECT count(*) FROM ` + tbl)
	}
	return m
}

func (f *fx) unchanged(before map[string]int) {
	f.t.Helper()
	for tbl, n := range f.written() {
		if n != before[tbl] {
			f.t.Errorf("%d rows in %s, %d before", n, tbl, before[tbl])
		}
	}
}

func TestChosenOrganizationAndSiteAreJoined(t *testing.T) {
	f := renamed(t)
	id := f.begin()
	before := f.written()

	// Without a choice the differently named ones are made again.
	plan := f.preview(id, PlanInput{})
	if plan.Organizations[0].Action != ActionCreate || !plan.Organizations[0].Used || planComputer(plan, "SRV-01").Sort != SortCanMove {
		t.Fatalf("without a choice %+v", plan.Organizations[0])
	}
	if s := planSite(plan, 11); s.OrganizationID != nil || !s.OrganizationNew || s.OrganizationName != "Contoso" {
		t.Errorf("a site of an organization to be made %+v", s)
	}

	// The default organization alone: its sites are still matched by name.
	plan = f.preview(id, PlanInput{Organizations: f.joins().Organizations})
	if o := plan.Organizations[0]; o.Action != ActionJoin || !o.Chosen || !o.Used || planSite(plan, 11).Action != ActionCreate || planSite(plan, 11).Chosen {
		t.Errorf("organization alone %+v", o)
	}

	plan = f.preview(id, f.joins())
	o, main, ware := plan.Organizations[0], planSite(plan, 11), planSite(plan, 12)
	if o.Action != ActionJoin || !o.Chosen || o.Name != "Contoso LLC" || o.OrganizationID == nil || *o.OrganizationID != f.contoso {
		t.Errorf("organization %+v", o)
	}
	if main.Action != ActionJoin || !main.Chosen || main.Name != "HQ" || main.SiteID == nil || *main.SiteID != f.mainOffice ||
		main.TimezoneFrom != "site" || *main.OrganizationID != f.contoso || main.OrganizationName != "Contoso LLC" || main.OrganizationNew {
		t.Errorf("site %+v", main)
	}
	if ware.Action != ActionCreate || ware.Chosen || ware.SiteID != nil || *ware.OrganizationID != f.contoso {
		t.Errorf("the other site %+v", ware)
	}
	if pc := planComputer(plan, "SRV-01"); pc.Sort != SortAlready || pc.DeviceID == nil || *pc.DeviceID != f.srv {
		t.Errorf("SRV-01 %+v", pc)
	}
	f.unchanged(before)

	done := f.importNow(id, f.joins())
	if done.Counts.OrganizationsJoined != 1 || done.Counts.SitesJoined != 1 || done.Counts.Already != 1 {
		t.Errorf("counts %+v", done.Counts)
	}
	if f.text(`SELECT state || ' ' || matched_by FROM trmm_expected_computers WHERE device_id = $1`, f.srv) != "moved already" {
		t.Error("SRV-01 is not linked")
	}
	if f.count(`SELECT count(*) FROM sites WHERE organization_id = $1 AND name = 'Warehouse'`, f.contoso) != 1 {
		t.Error("Warehouse is not in the chosen organization")
	}
	if got := f.text(`SELECT details->'chosenOrganizations'->>'1' || ' ' || (details->'chosenSites'->>'11') FROM audit_log WHERE action = 'trmm.import'`); got != f.contoso.String()+" "+f.mainOffice.String() {
		t.Errorf("audit %q", got)
	}

	// A second run keeps the links, with no choice or the same one.
	for name, in := range map[string]PlanInput{"none": {}, "the same": f.joins()} {
		again := f.importNow(id, in)
		o, main := again.Organizations[0], planSite(again, 11)
		if o.Action != ActionLinked || o.Chosen || main.Action != ActionLinked || main.Chosen || *main.SiteID != f.mainOffice {
			t.Errorf("%s: %+v %+v", name, o, main)
		}
		if pc := planComputer(again, "WS-01"); pc.Sort != SortCanMove {
			t.Errorf("%s: a computer is not a duplicate of itself: %+v", name, pc)
		}
	}
	// A link is not changed by a choice.
	other := f.org("Northwind")
	elsewhere := f.site(f.contoso, "Annex")
	f.refused(id, PlanInput{Organizations: map[string]string{"1": other.String()}}, "organizations", "already linked")
	f.refused(id, PlanInput{Sites: map[string]string{"11": elsewhere.String()}}, "sites", "already linked")
	f.refused(id, PlanInput{NewSiteOrganizations: map[string]string{"11": f.contoso.String()}}, "newSiteOrganizations", "already linked")
	f.refused(id, PlanInput{NewSiteOrganizations: map[string]string{"11": NewOrganization}}, "newSiteOrganizations", "already linked")
}

// Any TRMM site goes to any site of any organization; several may go to one.
// An organization nothing needs is not made, and its client not linked.
func TestAnySiteGoesAnywhere(t *testing.T) {
	f := renamed(t)
	id := f.begin()
	northwind := f.org("Northwind")
	annex := f.site(northwind, "Annex")
	before := f.written()
	// Both of Contoso's sites into one site, Fabrikam's into another
	// organization's.
	in := PlanInput{
		Organizations: map[string]string{"2": northwind.String()},
		Sites:         map[string]string{"11": f.mainOffice.String(), "12": f.mainOffice.String(), "21": annex.String()},
	}
	plan := f.preview(id, in)
	f.unchanged(before)
	if c := plan.Organizations[0]; c.Used || c.OrganizationID != nil || c.Action != ActionCreate {
		t.Errorf("Contoso needs no organization: %+v", c)
	}
	if fab := plan.Organizations[1]; !fab.Used || *fab.OrganizationID != northwind {
		t.Errorf("Fabrikam's site is in its chosen organization: %+v", fab)
	}
	if plan.Counts.OrganizationsCreated != 0 || plan.Counts.SitesCreated != 0 || plan.Counts.SitesJoined != 3 || plan.Counts.OrganizationsJoined != 1 {
		t.Errorf("counts %+v", plan.Counts)
	}
	f.importNow(id, in)
	if f.count(`SELECT count(*) FROM organizations`) != before["organizations"] || f.count(`SELECT count(*) FROM sites`) != before["sites"] {
		t.Error("something was made")
	}
	if f.clientLinks("1") != 0 || f.clientLinks("2") != 1 {
		t.Error("client links")
	}
	if f.count(`SELECT count(*) FROM trmm_expected_computers WHERE site_id = $1`, f.mainOffice) != 8 ||
		f.count(`SELECT count(*) FROM trmm_expected_computers WHERE site_id = $1 AND organization_id = $2`, annex, northwind) != 2 {
		t.Error("expected computers are not at their destinations")
	}
}

func TestNewSitesInChosenOrganizations(t *testing.T) {
	f := renamed(t)
	id := f.begin()
	northwind := f.org("Northwind")
	taken := f.site(northwind, "warehouse")
	before := f.written()
	// Head Office in a new Fabrikam although Fabrikam's default is Northwind;
	// Warehouse in Northwind, which has a site of its name.
	in := PlanInput{
		Organizations:        map[string]string{"2": northwind.String()},
		NewSiteOrganizations: map[string]string{"12": northwind.String(), "21": NewOrganization},
	}
	plan := f.preview(id, in)
	f.unchanged(before)
	ware, head := planSite(plan, 12), planSite(plan, 21)
	if ware.Action != ActionJoin || ware.Chosen || *ware.SiteID != taken {
		t.Errorf("a new site of a name taken joins it: %+v", ware)
	}
	if head.Action != ActionCreate || !head.OrganizationNew || head.OrganizationID != nil || head.OrganizationName != "Fabrikam" {
		t.Errorf("Head Office %+v", head)
	}
	if fab := plan.Organizations[1]; fab.Used || fab.OrganizationID != nil {
		t.Errorf("Fabrikam's default is not used: %+v", fab)
	}
	// Main Office, with no entry, is in Contoso's default: made once, also
	// with another site asking for the organization of that name.
	in.NewSiteOrganizations["12"] = NewOrganization
	f.importNow(id, in)
	if f.count(`SELECT count(*) FROM organizations WHERE name = 'Contoso'`) != 1 ||
		f.count(`SELECT count(*) FROM sites s JOIN organizations o ON o.id = s.organization_id WHERE o.name = 'Contoso'`) != 2 ||
		f.count(`SELECT count(*) FROM sites s JOIN organizations o ON o.id = s.organization_id WHERE o.name = 'Fabrikam' AND s.name = 'Head Office'`) != 1 {
		t.Error("the new organizations")
	}
	if f.clientLinks("1") != 1 || f.clientLinks("2") != 0 {
		t.Error("client links")
	}
	if got := f.text(`SELECT details->'chosenNewSiteOrganizations'->>'21' FROM audit_log WHERE action = 'trmm.import'`); got != NewOrganization {
		t.Errorf("audit %q", got)
	}
}

func TestOneNewOrganizationForSitesInIt(t *testing.T) {
	f := renamed(t)
	id := f.begin()
	northwind := f.org("Northwind")
	// The first of Contoso's sites asks for the organization by name, the
	// second takes the default: one organization, which the client is linked
	// to.
	in := PlanInput{NewSiteOrganizations: map[string]string{"11": NewOrganization, "21": northwind.String()}}
	done := f.importNow(id, in)
	if done.Counts.OrganizationsCreated != 1 || done.Counts.SitesCreated != 3 || !done.Organizations[0].Used || f.clientLinks("1") != 1 {
		t.Errorf("counts %+v", done.Counts)
	}
	if s := planSite(done, 21); *s.OrganizationID != northwind || s.OrganizationName != "Northwind" || s.OrganizationNew {
		t.Errorf("Head Office %+v", s)
	}
}

// Computers going to one site are told apart, also from those an earlier
// import expects there.
func TestDuplicatesAtTheDestination(t *testing.T) {
	f := renamed(t)
	add := func(site int64, n int, host, serial string) {
		a := listAgent(n, host, "Warehouse", "Contoso", "windows", "amd64", win11, "online", serial, "workstation")
		f.trmm.mu.Lock()
		f.trmm.agents[site] = append(f.trmm.agents[site], a)
		f.trmm.details[agentID(n)] = detailOf(a, site, "Europe/London", manualPolicy)
		f.trmm.mu.Unlock()
	}
	add(12, 30, "ws-01", "SN-OTHER-0030")
	id := f.begin()
	// Head Office is left for later.
	if _, err := f.svc.ChooseSites(f.ctx, f.super, id, SiteChoice{SiteIDs: []int64{11, 12}}, fakeKey); err != nil {
		t.Fatal(err)
	}
	both := PlanInput{Sites: map[string]string{"11": f.mainOffice.String(), "12": f.mainOffice.String()}}
	plan := f.preview(id, both)
	for _, host := range []string{"WS-01", "ws-01"} {
		if pc := planComputer(plan, host); pc.Sort != SortNeedsLook || pc.Reason != ReasonHostTwoSites {
			t.Errorf("%s: %+v", host, pc)
		}
	}
	f.importNow(id, both)

	// A later import of another TRMM site into the same site.
	add(21, 31, "lnx-01", "SN-NEW-0031")
	add(21, 32, "PC-32", "SN-LNX-0005")
	add(21, 33, "PC-33", "SN-NEW-0033")
	if _, err := f.svc.ChooseSites(f.ctx, f.super, id, SiteChoice{SiteIDs: []int64{21}}, fakeKey); err != nil {
		t.Fatal(err)
	}
	plan = f.preview(id, PlanInput{Sites: map[string]string{"21": f.mainOffice.String()}})
	for host, reason := range map[string]string{"lnx-01": ReasonHostTwoSites, "PC-32": ReasonDuplicateSerial, "PC-33": ""} {
		if pc := planComputer(plan, host); pc.Reason != reason {
			t.Errorf("%s: %+v", host, pc)
		}
	}
	// Elsewhere they are no duplicates.
	plan = f.preview(id, PlanInput{})
	if pc := planComputer(plan, "PC-32"); pc.Sort != SortCanMove {
		t.Errorf("in its own site: %+v", pc)
	}
}

// refused wants both the preview and the import to refuse in, writing nothing.
func (f *fx) refused(id uuid.UUID, in PlanInput, field, words string) {
	f.t.Helper()
	before := f.written()
	for name, run := range map[string]func() error{
		"preview": func() error { _, err := f.svc.Preview(f.ctx, f.super, id, in, fakeKey); return err },
		"import":  func() error { _, err := f.svc.Import(f.ctx, f.super, id, in, fakeKey); return err },
	} {
		err := run()
		ae, ok := apperr.As(err)
		if !ok || ae.Kind != apperr.KindInvalid || !strings.Contains(ae.Fields[field], words) {
			f.t.Errorf("%s of %+v: %v", name, in, err)
		}
	}
	f.unchanged(before)
}

func TestChoicesThatCannotBeKeptAreRefused(t *testing.T) {
	f := renamed(t)
	id := f.begin()
	quick := f.id(`INSERT INTO sites (organization_id, name, timezone, kind) VALUES ($1, 'Quick Assist', 'UTC', 'quick_assist') RETURNING id`, f.contoso)
	org, site, none := f.contoso.String(), f.mainOffice.String(), uuid.NewString()
	type m = map[string]string
	for _, c := range []struct {
		in           PlanInput
		field, words string
	}{
		{PlanInput{Organizations: m{"x": org}}, "organizations", "not a TacticalRMM ID"},
		{PlanInput{Organizations: m{"01": org}}, "organizations", "not a TacticalRMM ID"},
		{PlanInput{Organizations: m{"1": "Contoso"}}, "organizations", "not an EasyRMM ID"},
		{PlanInput{Organizations: m{"99": org}}, "organizations", "no site chosen"},
		{PlanInput{Organizations: m{"1": none}}, "organizations", "not in EasyRMM"},
		{PlanInput{Sites: m{"x": site}}, "sites", "not a TacticalRMM ID"},
		{PlanInput{Sites: m{"11": ""}}, "sites", "not an EasyRMM ID"},
		{PlanInput{Sites: m{"99": site}}, "sites", "not chosen for this import"},
		{PlanInput{Sites: m{"11": none}}, "sites", "not in EasyRMM"},
		{PlanInput{Sites: m{"11": quick.String()}}, "sites", "not in EasyRMM"},
		{PlanInput{NewSiteOrganizations: m{"x": org}}, "newSiteOrganizations", "not a TacticalRMM ID"},
		{PlanInput{NewSiteOrganizations: m{"11": "newest"}}, "newSiteOrganizations", "not an EasyRMM ID"},
		{PlanInput{NewSiteOrganizations: m{"11": uuid.Nil.String()}}, "newSiteOrganizations", "not an EasyRMM ID"},
		{PlanInput{NewSiteOrganizations: m{"99": org}}, "newSiteOrganizations", "not chosen for this import"},
		{PlanInput{NewSiteOrganizations: m{"11": none}}, "newSiteOrganizations", "not in EasyRMM"},
		{PlanInput{Sites: m{"11": site}, NewSiteOrganizations: m{"11": org}}, "newSiteOrganizations", "both"},
	} {
		f.refused(id, c.in, c.field, c.words)
	}
}

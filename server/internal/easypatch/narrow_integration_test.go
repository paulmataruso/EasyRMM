//go:build integration

package easypatch

import (
	"errors"
	"fmt"
	"slices"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/easypatch/eptest"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A site or a device group narrows the jobs, alerts and counts to its
// devices; a caller narrows only to places they see patching of, and an
// organization asked for alone reads as before.
func TestNarrowToPlace(t *testing.T) {
	f := newAlertFixture(t)
	ctx := f.ctx
	group := f.id(`INSERT INTO device_groups (organization_id, site_id, name) VALUES ($1, $2, 'Servers') RETURNING id`, f.acme, f.hq)
	empty := f.id(`INSERT INTO device_groups (organization_id, site_id, name) VALUES ($1, $2, 'Empty') RETURNING id`, f.acme, f.hq)
	f.exec(`UPDATE devices SET device_group_id = $1 WHERE id = $2`, group, f.web)
	jWeb := f.engine.AddJob(f.eWeb.ID, "UpdateScan", "Manual")
	jDB := f.engine.AddJob(f.eDB.ID, "UpdateScan", "Manual")

	jobs := func(c access.Caller, q JobsQuery) []uuid.UUID {
		t.Helper()
		l, err := f.svc.Jobs(ctx, c, q)
		if err != nil {
			t.Fatalf("jobs %+v: %v", q, err)
		}
		ids := []uuid.UUID{}
		for _, j := range l.Items {
			ids = append(ids, j.ID)
		}
		return ids
	}
	alerts := func(c access.Caller, q AlertsQuery) []uuid.UUID {
		t.Helper()
		l, err := f.svc.Alerts(ctx, c, q)
		if err != nil {
			t.Fatalf("alerts %+v: %v", q, err)
		}
		return alertIDs(l)
	}

	for _, c := range []struct {
		name   string
		who    access.Caller
		org    uuid.UUID
		at     Place
		jobs   []uuid.UUID
		alerts []uuid.UUID
		open   int
	}{
		{"site", f.admin, f.acme, Place{SiteID: f.hq}, []uuid.UUID{jWeb}, []uuid.UUID{f.aWeb}, 1},
		{"other site", f.tech, uuid.Nil, Place{SiteID: f.branch}, []uuid.UUID{jDB}, []uuid.UUID{f.aDB}, 1},
		{"group", f.tech, f.acme, Place{GroupID: group}, []uuid.UUID{jWeb}, []uuid.UUID{f.aWeb}, 1},
		{"group of the site", f.siteTech, f.acme, Place{SiteID: f.hq, GroupID: group}, []uuid.UUID{jWeb}, []uuid.UUID{f.aWeb}, 1},
		{"empty group", f.admin, uuid.Nil, Place{GroupID: empty}, nil, nil, 0},
	} {
		got := jobs(c.who, JobsQuery{OrganizationID: c.org, Place: c.at})
		if !slices.Equal(got, c.jobs) && len(got)+len(c.jobs) > 0 {
			t.Errorf("%s jobs: %v, want %v", c.name, got, c.jobs)
		}
		got = alerts(c.who, AlertsQuery{OrganizationID: c.org, Place: c.at})
		if !slices.Equal(got, c.alerts) && len(got)+len(c.alerts) > 0 {
			t.Errorf("%s alerts: %v, want %v", c.name, got, c.alerts)
		}
		sum, err := f.svc.AlertCounts(ctx, c.who, c.org, c.at)
		if err != nil || sum.Open != c.open || sum.Capped {
			t.Errorf("%s counts: %+v, %v", c.name, sum, err)
		}
	}

	// A device outside the place shows nothing.
	if got := jobs(f.admin, JobsQuery{DeviceID: f.dbHost, Place: Place{SiteID: f.hq}}); len(got) != 0 {
		t.Fatalf("device of another site's jobs: %v", got)
	}
	if got := alerts(f.admin, AlertsQuery{DeviceID: f.dbHost, Place: Place{SiteID: f.hq}}); len(got) != 0 {
		t.Fatalf("device of another site's alerts: %v", got)
	}
	if got := jobs(f.admin, JobsQuery{DeviceID: f.web, Place: Place{GroupID: group}}); !slices.Equal(got, []uuid.UUID{jWeb}) {
		t.Fatalf("device of the group's jobs: %v", got)
	}

	// Without a site or group an organization reads as before.
	if got := jobs(f.admin, JobsQuery{OrganizationID: f.acme}); len(got) != 2 {
		t.Fatalf("organization's jobs: %v", got)
	}
	if got := alerts(f.admin, AlertsQuery{OrganizationID: f.acme}); len(got) != 4 {
		t.Fatalf("organization's alerts: %v", got)
	}
	if sum, err := f.svc.AlertCounts(ctx, f.admin, f.acme, Place{}); err != nil || sum.Open != 4 {
		t.Fatalf("organization's counts: %+v, %v", sum, err)
	}

	// Who may narrow to what.
	outsider := f.user("gus@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.globex})
	call := func(c access.Caller, org uuid.UUID, at Place) []error {
		_, e1 := f.svc.Jobs(ctx, c, JobsQuery{OrganizationID: org, Place: at})
		_, e2 := f.svc.Alerts(ctx, c, AlertsQuery{OrganizationID: org, Place: at})
		_, e3 := f.svc.AlertCounts(ctx, c, org, at)
		return []error{e1, e2, e3}
	}
	for _, c := range []struct {
		name  string
		who   access.Caller
		org   uuid.UUID
		at    Place
		field string
	}{
		{"another site's technician", f.siteTech, uuid.Nil, Place{SiteID: f.branch}, ""},
		{"another organization's technician", outsider, uuid.Nil, Place{SiteID: f.hq}, ""},
		{"another organization's group", outsider, uuid.Nil, Place{GroupID: group}, ""},
		{"unknown site", f.admin, uuid.Nil, Place{SiteID: uuid.New()}, ""},
		{"unknown group", f.admin, uuid.Nil, Place{GroupID: uuid.New()}, ""},
		{"site of another organization", f.admin, f.globex, Place{SiteID: f.hq}, "siteId"},
		{"group of another organization", f.admin, f.globex, Place{GroupID: group}, "groupId"},
		{"group of another site", f.admin, uuid.Nil, Place{SiteID: f.branch, GroupID: group}, "groupId"},
	} {
		for i, err := range call(c.who, c.org, c.at) {
			var ae *apperr.Error
			if c.field != "" {
				if fieldOf(err) != c.field {
					t.Errorf("%s (%d): %v", c.name, i, err)
				}
			} else if !errors.As(err, &ae) || ae.Kind != apperr.KindNotFound {
				t.Errorf("%s (%d): %v", c.name, i, err)
			}
		}
	}

	// A site's entries past the organization's first page are still found.
	for i := range PageSize {
		f.engine.AddAlert(eptest.AlertInfo{RuleType: "EndpointOffline", Severity: "Critical", Title: fmt.Sprintf("db %d", i),
			Org: f.epAcme, Endpoint: &f.eDB.ID})
		f.engine.AddJob(f.eDB.ID, "UpdateScan", "Manual")
	}
	if got := jobs(f.admin, JobsQuery{Place: Place{SiteID: f.hq}}); !slices.Equal(got, []uuid.UUID{jWeb}) {
		t.Fatalf("old jobs of the site: %v", got)
	}
	if got := alerts(f.admin, AlertsQuery{Place: Place{SiteID: f.hq}}); !slices.Equal(got, []uuid.UUID{f.aWeb}) {
		t.Fatalf("old alerts of the site: %v", got)
	}
	l, err := f.svc.Jobs(ctx, f.admin, JobsQuery{Place: Place{SiteID: f.branch}})
	if err != nil || len(l.Items) != PageSize || !l.Capped {
		t.Fatalf("capped jobs: %d %v %v", len(l.Items), l.Capped, err)
	}
	if sum, err := f.svc.AlertCounts(ctx, f.admin, uuid.Nil, Place{SiteID: f.branch}); err != nil || sum.Open != PageSize+1 {
		t.Fatalf("counts past a page: %+v, %v", sum, err)
	}
}

func TestNarrowPages(t *testing.T) {
	calls := 0
	read := func(page int) (Page[int], error) {
		calls++
		return Page[int]{Items: []int{page}, TotalCount: PageSize * 1000}, nil
	}
	out, capped, err := narrowPages(read, func(int) bool { return false }, PageSize)
	if err != nil || len(out) != 0 || !capped || calls != maxNarrowPages {
		t.Fatalf("stops at the last page it reads: %v %v %v %d", out, capped, err, calls)
	}
	if out, capped, _ := narrowPages(read, func(int) bool { return true }, 2); len(out) != 2 || !capped {
		t.Fatalf("stops when enough match: %v %v", out, capped)
	}
	boom := errors.New("boom")
	if _, _, err := narrowPages(func(int) (Page[int], error) { return Page[int]{}, boom }, func(int) bool { return true }, 0); !errors.Is(err, boom) {
		t.Fatalf("read error: %v", err)
	}
}

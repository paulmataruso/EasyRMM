//go:build integration

package logstore_test

import (
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func TestOverviewCountsFromFactsWithinTheCallersReach(t *testing.T) {
	f := newFleetFx(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	acme := f.user("acme@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.ingest(f.device1(), batch(10,
		sealed(t, "linux.nginx", logblock.Event{Time: t0, Level: "error", ID: "502", Message: "upstream timed out"}, logblock.Event{Time: t0.Add(time.Minute), Level: "info", ID: "200", Message: "ok"}),
		sealed(t, "linux.bind", logblock.Event{Time: t0, Level: "warn", ID: "lame", Message: "lame server"}),
	))
	f.ingest(f.other, batch(10, sealed(t, "windows.iis", logblock.Event{Time: t0, Level: "info", ID: "200", Message: "GET /"})))

	q := logstore.OverviewQuery{Since: t0.Add(-time.Hour), Until: t0.Add(2 * time.Hour)}
	o, err := f.svc.Overview(f.ctx, super, q)
	if err != nil {
		t.Fatal(err)
	}
	apps := map[string]logstore.AppCount{}
	for _, a := range o.Apps {
		apps[a.App] = a
	}
	if apps["nginx"].Events != 2 || apps["nginx"].Errors != 1 || apps["bind"].Warns != 1 || apps["iis"].Events != 1 || len(apps) != 3 {
		t.Fatalf("applications: %+v", o.Apps)
	}
	if o.Levels["error"] < 2 || o.Total < 10 || len(o.Series) == 0 || o.Bucket != "hour" {
		t.Fatalf("totals: %+v", o)
	}
	if len(o.Devices) == 0 || o.Devices[0].Name == "" {
		t.Fatalf("devices: %+v", o.Devices)
	}
	codes := map[string]int64{}
	for _, c := range o.Codes {
		codes[c.Code] = c.Events
	}
	if codes["502"] != 1 || codes["4624"] < 3 {
		t.Fatalf("codes: %v", codes)
	}
	// An organization's administrator never sees another organization's.
	o, err = f.svc.Overview(f.ctx, acme, q)
	if err != nil {
		t.Fatal(err)
	}
	for _, a := range o.Apps {
		if a.App == "iis" {
			t.Fatal("another organization's application is counted")
		}
	}
	// Filters narrow it, and facets answer without the charts.
	q.Apps = []string{"nginx"}
	if o, err = f.svc.Overview(f.ctx, super, q); err != nil || o.Total != 2 {
		t.Fatalf("filtered: %+v %v", o, err)
	}
	q.Apps, q.Facets = nil, true
	if o, err = f.svc.Overview(f.ctx, super, q); err != nil || len(o.Series) != 0 || len(o.Apps) != 3 {
		t.Fatalf("facets: %+v %v", o, err)
	}
	if _, err = f.svc.Overview(f.ctx, f.user("nobody@example.com"), q); err == nil {
		t.Fatal("a person who may read no logs was given charts")
	}
}

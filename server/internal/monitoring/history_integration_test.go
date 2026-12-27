//go:build integration

package monitoring

import (
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// raised inserts an alert on a device, open or resolved long ago.
func (f *fixture) raised(device uuid.UUID, resolved bool) uuid.UUID {
	f.t.Helper()
	if resolved {
		return f.id(`INSERT INTO alerts (device_id, name, kind, minutes, severity, value, last_value, status, opened_at, resolved_at, resolution)
			VALUES ($1, 'Old disk', 'disk', 5, 'warning', 96, 96, 'resolved', now() - interval '900 days', now() - interval '899 days', 'cleared')
			RETURNING id`, device)
	}
	return f.id(`INSERT INTO alerts (device_id, name, kind, minutes, severity, value, last_value)
		VALUES ($1, 'Disk', 'disk', 5, 'critical', 97, 97) RETURNING id`, device)
}

func (f *fixture) history(c access.Caller, q AlertQuery) map[uuid.UUID]*Alert {
	f.t.Helper()
	q.Limit = 100
	if q.Status == "" {
		q.Status = FilterResolved
	}
	list, _, err := f.svc.ListAlerts(f.ctx, c, q)
	if err != nil {
		f.t.Fatal(err)
	}
	out := map[uuid.UUID]*Alert{}
	for _, a := range list {
		out[a.ID] = a
	}
	return out
}

// TestOldAlertsAreKept: no retention removes a resolved alert, however old.
func TestOldAlertsAreKept(t *testing.T) {
	f := newFixture(t)
	f.exec(`UPDATE alert_policies SET enabled = false`)
	pc := f.device(f.acme, f.hq, "pc", 0)
	old := f.raised(pc, true)
	f.evaluate()
	if got := f.history(f.super, AlertQuery{DeviceID: pc}); got[old] == nil {
		t.Fatalf("an old resolved alert is gone: %v", got)
	}
}

// TestRemovedDevicesAlertsAreKept: removing a device keeps its alerts, the
// open ones resolved, under its name, for its organization only.
func TestRemovedDevicesAlertsAreKept(t *testing.T) {
	f := newFixture(t)
	f.exec(`UPDATE alert_policies SET enabled = false`)
	hqTech := f.user("hq@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	orgTech := f.user("org@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	other := f.user("other@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.globex})
	pc := f.device(f.acme, f.hq, "reception-pc", 0)
	old, open := f.raised(pc, true), f.raised(pc, false)

	f.exec(`DELETE FROM devices WHERE id = $1`, pc)

	for name, c := range map[string]access.Caller{"site": hqTech, "organization": orgTech, "super": f.super} {
		got := f.history(c, AlertQuery{OrganizationID: f.acme})
		for _, id := range []uuid.UUID{old, open} {
			a := got[id]
			if a == nil || a.DeviceID != nil || a.DeviceName != "reception-pc" || a.OrganizationName != "Acme" || a.SiteName != "HQ" || a.CanManage {
				t.Fatalf("%s: kept alert = %+v", name, a)
			}
		}
		if got[open].Resolution != "not_covered" || got[open].ResolvedAt == nil {
			t.Fatalf("the open alert = %+v", got[open])
		}
		if a, err := f.svc.GetAlert(f.ctx, c, old); err != nil || a.DeviceName != "reception-pc" {
			t.Fatalf("%s: reading it: %+v %v", name, a, err)
		}
	}
	if got := f.history(other, AlertQuery{Status: FilterAll}); len(got) != 0 {
		t.Fatalf("another organization sees %v", got)
	}
	// The open alert's journal reads as before: the device was removed.
	if n := f.count(`SELECT count(*) FROM notification_events WHERE subject_id = $1 AND event = 'deleted' AND new_row->>'reason' = 'device_removed'`, open); n != 1 {
		t.Fatalf("journal entries: %d", n)
	}
}

// TestMovedDevicesAlertsStay: a device moved to another organization leaves
// its alerts with the old one, and nothing of them reaches the new one.
func TestMovedDevicesAlertsStay(t *testing.T) {
	f := newFixture(t)
	f.exec(`UPDATE alert_policies SET enabled = false`)
	acme := f.user("acme@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	globex := f.user("globex@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.globex})
	pc := f.device(f.acme, f.hq, "laptop", 0)
	old, open := f.raised(pc, true), f.raised(pc, false)

	f.exec(`UPDATE devices SET organization_id = $2, site_id = $3, name = 'renamed' WHERE id = $1`, pc, f.globex, f.plant)

	got := f.history(acme, AlertQuery{})
	for _, id := range []uuid.UUID{old, open} {
		if a := got[id]; a == nil || a.DeviceID != nil || a.DeviceName != "laptop" || a.OrganizationID != f.acme || a.SiteID != f.hq {
			t.Fatalf("the old organization's alert = %+v", a)
		}
	}
	for name, q := range map[string]AlertQuery{"all": {Status: FilterAll}, "device": {Status: FilterAll, DeviceID: pc}} {
		if got := f.history(globex, q); len(got) != 0 {
			t.Fatalf("the new organization sees (%s) %v", name, got)
		}
	}
	for name, c := range map[string]access.Caller{"old": acme, "new": globex, "super": f.super} {
		sum, err := f.svc.Summarize(f.ctx, c)
		if err != nil {
			t.Fatal(err)
		}
		counts, err := f.svc.ActiveByDevice(f.ctx, c)
		if err != nil {
			t.Fatal(err)
		}
		if sum.Active != 0 || len(counts) != 0 {
			t.Fatalf("%s still counts: %+v %+v", name, sum, counts)
		}
	}
	if n := f.count(`SELECT count(*) FROM alerts WHERE device_id = $1`, pc); n != 0 {
		t.Fatalf("%d alerts still point at the device", n)
	}
}

// TestDeletedOrganizationsAlertsGo: deleting an organization, once its
// devices and sites are gone, deletes the alerts it kept, adds nothing to the
// notification journal, and leaves another organization's alerts alone.
func TestDeletedOrganizationsAlertsGo(t *testing.T) {
	f := newFixture(t)
	f.exec(`UPDATE alert_policies SET enabled = false`)
	gone := f.id(`INSERT INTO organizations (name) VALUES ('Initech') RETURNING id`)
	office := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Office') RETURNING id`, gone)
	pc := f.device(gone, office, "front-desk", 0)
	old, open := f.raised(pc, true), f.raised(pc, false)
	stays := f.device(f.globex, f.plant, "press", 0)
	kept := f.raised(stays, true)
	f.exec(`DELETE FROM devices WHERE id = $1`, pc)
	journal := f.count(`SELECT count(*) FROM notification_events`)

	f.exec(`DELETE FROM sites WHERE id = $1`, office)
	if n := f.count(`SELECT count(*) FROM alerts WHERE id = ANY($1)`, []uuid.UUID{old, open}); n != 2 {
		t.Fatalf("deleting the site took %d of its 2 alerts", 2-n)
	}
	f.exec(`DELETE FROM organizations WHERE id = $1`, gone)

	if n := f.count(`SELECT count(*) FROM alerts WHERE organization_id = $1 OR id = ANY($2)`, gone, []uuid.UUID{old, open}); n != 0 {
		t.Fatalf("%d alerts outlived their organization", n)
	}
	if n := f.count(`SELECT count(*) FROM notification_events`); n != journal {
		t.Fatalf("the journal grew from %d to %d", journal, n)
	}
	if got := f.history(f.super, AlertQuery{Status: FilterAll}); got[kept] == nil {
		t.Fatalf("another organization's alert is gone: %v", got)
	}
}

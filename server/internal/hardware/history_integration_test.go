//go:build integration

package hardware_test

import (
	"errors"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/hardware"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Hardware history, power supplies, the management controller and "read now"
// (ADR-0065, slices 6 to 8), against real PostgreSQL.

func wearReport(full int64) agentproto.HardwareReport {
	return agentproto.HardwareReport{
		Batteries: &agentproto.BatteryReport{Section: agentproto.Section{State: agentproto.FactRead}, Batteries: []agentproto.Battery{{
			Name: "BAT0", Unit: agentproto.UnitMWh, DesignCapacity: agentproto.Read(57000), FullCapacity: agentproto.Read(full),
			Cycles: agentproto.Read(10), ChargePercent: agentproto.Read(50), Status: agentproto.BatteryIdle}}},
		Sensors: &agentproto.SensorReport{Section: agentproto.Section{State: agentproto.FactRead}, Sensors: []agentproto.Sensor{
			{Kind: agentproto.SensorTemperature, Chip: "coretemp", Name: "Package", Value: agentproto.Read(61), High: agentproto.Read(90), Critical: agentproto.Read(100)},
			{Kind: agentproto.SensorFan, Chip: "nct", Name: "fan1", Value: agentproto.Read(1200)},
			{Kind: agentproto.SensorThrottle, Name: "core throttles", Value: agentproto.Read(3)},
		}},
	}
}

func TestSamplesAreOneAnHourAndHaveHistory(t *testing.T) {
	f := newFixture(t)
	dev := f.device(f.acme, f.hq, "laptop-01")
	f.sendReport(dev, wearReport(50000))
	// A reading right after: no new sample.
	f.sendReport(dev, wearReport(50000))
	// Only the battery's wear and the temperature are sampled: no fan, no
	// throttle counter, nothing of a section's own row.
	if n := f.count(`SELECT count(*) FROM device_hardware_item_samples`); n != 2 {
		t.Fatalf("%d samples", n)
	}
	if n := f.count(`SELECT count(*) FROM device_hardware_item_samples WHERE kind = 'sensor' AND item_key = 'temperature:coretemp/Package' AND metric = 61`); n != 1 {
		t.Error("the temperature is not sampled")
	}
	// Two earlier hours and a day: wear 5, 8, now 12.
	f.exec(`DELETE FROM device_hardware_item_samples WHERE kind = 'battery'`)
	f.exec(`INSERT INTO device_hardware_item_samples (device_id, kind, item_key, at, state, metric)
		VALUES ($1, 'battery', 'BAT0', now() - interval '2 hours', 'healthy', 5)`, dev)
	f.exec(`INSERT INTO device_hardware_item_samples (device_id, kind, item_key, at, state, metric)
		VALUES ($1, 'battery', 'BAT0', now() - interval '1 day', 'healthy', 3)`, dev)
	f.sendReport(dev, wearReport(50160)) // wear 12%
	tr, err := f.svc.History(f.ctx, f.super, dev, "battery", "BAT0", 30)
	if err != nil {
		t.Fatal(err)
	}
	if len(tr.Points) != 3 || tr.Points[0].Metric != 3 || tr.Points[2].Metric != 12 || tr.Change != 9 || tr.Days != 30 {
		t.Errorf("trend %+v", tr)
	}
	if tr, _ = f.svc.History(f.ctx, f.super, dev, "battery", "BAT0", 1); len(tr.Points) != 2 {
		t.Errorf("one day: %+v", tr.Points)
	}
	if tr, _ = f.svc.History(f.ctx, f.super, dev, "battery", "nothing", 30); tr.Points == nil || len(tr.Points) != 0 || tr.Change != 0 {
		t.Errorf("a thing with no history: %+v", tr)
	}
	for _, bad := range []struct {
		kind string
		days int
	}{{"fan", 30}, {"battery", 0}, {"battery", 731}} {
		if _, err := f.svc.History(f.ctx, f.super, dev, bad.kind, "BAT0", bad.days); err == nil {
			t.Errorf("%+v", bad)
		}
	}
	// Only whoever may view the device.
	other := f.device(f.other, f.plant, "theirs")
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	if _, err := f.svc.History(f.ctx, viewer, other, "battery", "BAT0", 30); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's device: %v", err)
	}
	if _, err := f.svc.History(f.ctx, viewer, dev, "battery", "BAT0", 30); err != nil {
		t.Errorf("a viewer's own device: %v", err)
	}
}

func TestOnlySixteenTemperaturesAreSampled(t *testing.T) {
	f := newFixture(t)
	dev := f.device(f.acme, f.hq, "srv-01")
	rep := agentproto.HardwareReport{Sensors: &agentproto.SensorReport{Section: agentproto.Section{State: agentproto.FactRead}}}
	for i := range 30 {
		rep.Sensors.Sensors = append(rep.Sensors.Sensors, agentproto.Sensor{Kind: agentproto.SensorTemperature, Chip: "ipmi",
			Name: "Temp " + string(rune('A'+i)), Value: agentproto.Read(40)})
	}
	f.sendReport(dev, rep)
	if n := f.count(`SELECT count(*) FROM device_hardware_item_samples`); n != hardware.MaxSampledTemperatures {
		t.Errorf("%d samples", n)
	}
}

func TestPurgeThinsItemSamples(t *testing.T) {
	f := newFixture(t)
	dev := f.device(f.acme, f.hq, "laptop-01")
	sample := func(at, state string, metric float64) {
		t.Helper()
		f.exec(`INSERT INTO device_hardware_item_samples (device_id, kind, item_key, at, state, metric)
			VALUES ($1, 'sensor', 'temperature:a/b', `+at+`, $2, $3)`, dev, state, metric)
	}
	day := `date_trunc('day', now() - interval '10 days', 'UTC')`
	sample(day+` + interval '1 hour'`, "healthy", 40)
	sample(day+` + interval '2 hours'`, "warning", 85)
	sample(day+` + interval '3 hours'`, "healthy", 41)
	sample(`date_trunc('day', now() - interval '9 days', 'UTC') + interval '1 hour'`, "healthy", 39)
	f.exec(`INSERT INTO device_hardware_item_samples (device_id, kind, item_key, at, daily, state, metric)
		SELECT $1, 'sensor', 'temperature:a/b', date_trunc('day', now() - make_interval(days => d), 'UTC'), true, 'healthy', 30
		FROM unnest(ARRAY[800, 803]) d`, dev)
	sample(`now()`, "healthy", 42)
	if err := f.svc.Purge(f.ctx); err != nil {
		t.Fatal(err)
	}
	var state string
	var metric float64
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT state, metric FROM device_hardware_item_samples WHERE daily AND at = `+day).Scan(&state, &metric)
	}); err != nil {
		t.Fatal(err)
	}
	if state != "warning" || metric != 85 {
		t.Errorf("the day: %s %v", state, metric)
	}
	if n := f.count(`SELECT count(*) FROM device_hardware_item_samples WHERE daily`); n != 2 {
		t.Errorf("%d daily rows, want the two thinned days", n)
	}
	if n := f.count(`SELECT count(*) FROM device_hardware_item_samples WHERE NOT daily`); n != 1 {
		t.Errorf("%d full rows, want today's", n)
	}
	if n := f.count(`SELECT count(*) FROM device_hardware_item_samples WHERE at < now() - interval '799 days'`); n != 0 {
		t.Error("a day past retention is kept")
	}
	f.exec(`DELETE FROM devices WHERE id = $1`, dev)
	if n := f.count(`SELECT count(*) FROM device_hardware_item_samples`); n != 0 {
		t.Errorf("%d samples left after the device's removal", n)
	}
}

func TestPowerSuppliesAndTheController(t *testing.T) {
	f := newFixture(t)
	dev := f.device(f.acme, f.hq, "srv-01")
	sec := agentproto.Section{State: agentproto.FactRead}
	f.sendReport(dev, agentproto.HardwareReport{
		Power: &agentproto.PowerReport{Section: sec, Supplies: []agentproto.PowerSupply{
			{Name: "PSU 1", Source: agentproto.SourceSMBIOS, Manufacturer: "Delta", MaxWatts: 750, Status: agentproto.SupplyOK},
			{Name: "PSU 2", Source: agentproto.SourceSMBIOS, Status: agentproto.SupplyOK, Unplugged: true},
			{Name: "PSU 3", Source: agentproto.SourceSMBIOS, Status: agentproto.SupplyNonCrit},
			{Name: "PS4 Status", Source: agentproto.SourceIPMI, Status: agentproto.SupplyCritical, Detail: "input lost", Unplugged: true},
			{Name: "Bay 5", Source: agentproto.SourceSMBIOS, Status: agentproto.SupplyNotPresent},
			{Name: "Odd", Source: "x", Status: "strange"},
			{Name: "PSU 1", Source: agentproto.SourceSMBIOS, Status: agentproto.SupplyOK},
		}},
		Controller: &agentproto.ControllerReport{Section: sec, IPMI: true, Firmware: "2.10", Vendor: "Dell", RedfishHostInterface: true},
	})
	got := f.items(f.super, dev)
	want := map[string]string{
		"psu/smbios:PSU 1": "healthy", "psu/smbios:PSU 2": "warning", "psu/smbios:PSU 3": "warning", "psu/ipmi:PS4 Status": "failing",
		"psu/smbios:Bay 5": "reported", "psu/smbios:Odd": "unknown", "psu/smbios:PSU 1#2": "healthy", "psu/": "reported",
	}
	for k, state := range want {
		if got[k].State != state {
			t.Errorf("%s is %q, want %s", k, got[k].State, state)
		}
	}
	if d := got["psu/ipmi:PS4 Status"].Detail; d != "The power supply reports: input lost." {
		t.Errorf("detail %q", d)
	}
	if d := got["psu/smbios:PSU 2"].Detail; d != "The power supply is not connected to mains power." {
		t.Errorf("unplugged %q", d)
	}
	if c := got["controller/"]; c.State != "reported" || c.Facts["vendor"] != "Dell" || c.Facts["firmware"] != "2.10" || c.Facts["redfishHostInterface"] != true {
		t.Errorf("controller %+v", c)
	}
	// A server without a controller device says why, not "healthy".
	f.sendReport(dev, agentproto.HardwareReport{
		Power:      &agentproto.PowerReport{Section: agentproto.Section{State: agentproto.FactUnsupported, Reason: agentproto.ReasonNotKept}},
		Controller: &agentproto.ControllerReport{Section: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNeedsCredentials}},
	})
	got = f.items(f.super, dev)
	if p, c := got["psu/"], got["controller/"]; p.State != "unsupported" || p.Reason != agentproto.ReasonNotKept || c.State != "unavailable" || c.Reason != agentproto.ReasonNeedsCredentials {
		t.Errorf("not read: %+v %+v", p, c)
	}
	if n := f.count(`SELECT count(*) FROM device_hardware_items WHERE kind = 'psu' AND item_key <> ''`); n != 0 {
		t.Errorf("%d supplies left from the earlier report", n)
	}
}

func TestReadNow(t *testing.T) {
	f := newFixture(t)
	dev := f.device(f.acme, f.hq, "laptop-01")
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	// No permission beyond seeing the device: a viewer's request is the one accepted.
	if err := f.svc.ReadNow(f.ctx, viewer, dev); err != nil {
		t.Fatalf("a viewer: %v", err)
	}
	f.exec(`DELETE FROM device_hardware_read_requests`)
	other := f.device(f.other, f.plant, "theirs")
	if err := f.svc.ReadNow(f.ctx, tech, other); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's device: %v", err)
	}
	if err := f.svc.ReadNow(f.ctx, tech, dev); err != nil {
		t.Fatal(err)
	}
	var e *apperr.Error
	if err := f.svc.ReadNow(f.ctx, tech, dev); !errors.As(err, &e) || e.Code != "read_now_too_soon" {
		t.Errorf("twice in a row: %v", err)
	}
	if n := f.count(`SELECT count(*) FROM device_hardware_read_requests WHERE delivered_at IS NULL`); n != 1 {
		t.Errorf("%d waiting requests", n)
	}
	// Carried to the agent: the request is delivered. After 5 minutes, again.
	f.exec(`UPDATE device_hardware_read_requests SET delivered_at = now(), requested_at = now() - interval '6 minutes'`)
	if err := f.svc.ReadNow(f.ctx, tech, dev); err != nil {
		t.Errorf("after the wait: %v", err)
	}
	if n := f.count(`SELECT count(*) FROM device_hardware_read_requests WHERE delivered_at IS NULL`); n != 1 {
		t.Errorf("%d waiting requests", n)
	}
	// A computer with no agent has nothing to ask.
	bare := f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform) VALUES ($1, $2, 'bare', 'bare', 'linux') RETURNING id`, f.acme, f.hq)
	if err := f.svc.ReadNow(f.ctx, tech, bare); !errors.As(err, &e) || e.Code != "no_agent" {
		t.Errorf("no agent: %v", err)
	}
}

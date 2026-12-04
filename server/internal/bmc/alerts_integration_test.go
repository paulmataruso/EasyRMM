//go:build integration

package bmc_test

import (
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/bmc"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
)

// A controller with no computer of its own is a server record without an agent,
// and a failing power supply it reports raises the server_hardware alert on that
// record, like on any device; the alert resolves when the supply is fine again.
func TestStandaloneControllerRaisesServerHardware(t *testing.T) {
	f := newFx(t)
	reader := f.device(f.hq, "reader")
	if err := f.svc.SetReader(f.ctx, f.admin, f.hq, &reader); err != nil {
		t.Fatal(err)
	}
	b, err := f.svc.Create(f.ctx, f.admin, f.hq, bmc.Input{Name: "Spare iDRAC", Address: "idrac-7.lan:8443", Username: "ro", Password: "pw"})
	if err != nil || !b.Agentless || b.DeviceName != "idrac-7.lan" {
		t.Fatalf("created = %+v %v", b, err)
	}
	mon := monitoring.New(f.db, audit.New(f.db, nil), time.Hour, time.Hour, slog.New(slog.NewTextHandler(io.Discard, nil)))
	read := func(status string) {
		t.Helper()
		rep := agentproto.RedfishReport{Section: agentproto.Section{State: agentproto.FactRead}, Fingerprint: strings.Repeat("c3", 32),
			Supplies: []agentproto.PowerSupply{{Name: "PSU 1", Source: agentproto.SourceRedfish, Status: status}}}
		if err := f.svc.Record(f.ctx, reader, agentproto.BMCReadings{Readings: []agentproto.BMCReading{{ID: b.ID.String(), Report: rep}}}); err != nil {
			t.Fatal(err)
		}
	}
	open := func() int {
		return f.count(`SELECT count(*) FROM alerts WHERE device_id = $1 AND kind = 'server_hardware' AND status <> 'resolved'`, b.DeviceID)
	}
	read(agentproto.SupplyOK)
	if _, err := mon.Evaluate(f.ctx); err != nil || open() != 0 {
		t.Fatalf("a healthy supply: %d alerts, %v", open(), err)
	}
	read(agentproto.SupplyCritical)
	if res, err := mon.Evaluate(f.ctx); err != nil || res.Opened != 1 || open() != 1 {
		t.Fatalf("a failing supply: %+v %d alerts, %v", res, open(), err)
	}
	read(agentproto.SupplyOK)
	if _, err := mon.Evaluate(f.ctx); err != nil || open() != 0 {
		t.Fatalf("a repaired supply: %d alerts, %v", open(), err)
	}
}

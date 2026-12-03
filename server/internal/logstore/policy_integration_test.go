//go:build integration

package logstore_test

import (
	"context"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/logstore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// policies gives each organization the policy the test chose.
type policies map[uuid.UUID]logstore.IngestPolicy

func (p policies) IngestPolicy(_ context.Context, org uuid.UUID) (logstore.IngestPolicy, error) {
	if v, ok := p[org]; ok {
		return v, nil
	}
	return logstore.DefaultPolicy(), nil
}

func TestBlocksGoInTheirOrganizationsRetentionClass(t *testing.T) {
	f := newFx(t)
	other := logstore.Device{ID: f.device(f.glob, f.plt, "gx1"), Organization: f.glob, Site: f.plt}
	f.store.SetPolicies(policies{
		f.acme: {RetentionDays: 90, DeviceDailyBytes: logstore.DailyBytes},
		f.glob: {RetentionDays: 7, Forward: true, DeviceDailyBytes: logstore.DailyBytes},
	})
	f.ingest(f.device1(), batch(1, sealed(t, "linux.auth", ev(0, "kept 90 days"))))
	f.ingest(other, batch(1, sealed(t, "linux.auth", ev(0, "forwarded only"))))
	if n := f.count(`SELECT count(*) FROM log_blocks WHERE organization_id = $1 AND tableoid::regclass::text LIKE 'log_blocks_d90%'`, f.acme); n != 1 {
		t.Fatalf("Acme's block is not in the 90 day class (%d)", n)
	}
	if n := f.count(`SELECT count(*) FROM log_blocks WHERE organization_id = $1 AND tableoid::regclass::text LIKE 'log_blocks_forward%'`, f.glob); n != 1 {
		t.Fatalf("Globex's block is not in the forward class (%d)", n)
	}
	// Forward only keeps no facts, and searches and the console never read it.
	if n := f.count(`SELECT count(*) FROM log_hourly_facts WHERE organization_id = $1`, f.glob); n != 0 {
		t.Fatalf("facts for an organization that forwards only: %d", n)
	}
	admin := f.user("root@msp.example", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	res, err := f.svc.Read(f.ctx, admin, other.ID, logstore.Query{Since: t0.Add(-time.Hour), Until: t0.Add(time.Hour)})
	if err != nil || len(res.Items) != 0 {
		t.Fatalf("a search read the forward class: %v %+v", err, res.Items)
	}
	res, err = f.svc.Read(f.ctx, admin, f.dev, logstore.Query{Since: t0.Add(-time.Hour), Until: t0.Add(time.Hour)})
	if err != nil || len(res.Items) != 1 {
		t.Fatalf("a stored block was not read: %v %+v", err, res.Items)
	}
}

func TestAnOrganizationsDailyQuotaBoundsItsDevicesTogether(t *testing.T) {
	f := newFx(t)
	b := sealed(t, "linux.auth", ev(0, "one"))
	f.store.SetPolicies(policies{f.acme: {RetentionDays: 30, DeviceDailyBytes: logstore.DailyBytes, OrganizationDailyBytes: int64(len(b.Data)) + 10}})
	if ack := f.ingest(f.device1(), batch(1, b)); ack.Refused != 0 {
		t.Fatalf("the first block was refused: %+v", ack)
	}
	second := logstore.Device{ID: f.device(f.acme, f.hq, "pc2"), Organization: f.acme, Site: f.hq}
	if ack := f.ingest(second, batch(1, sealed(t, "linux.auth", ev(time.Minute, "two")))); ack.Refused != 1 || ack.Seq != 1 {
		t.Fatalf("a device over its organization's limit: %+v", ack)
	}
}

func TestForwardersWalkBlocksInStoringOrderBelowTheHorizon(t *testing.T) {
	f := newFx(t)
	f.ingest(f.device1(), batch(1, sealed(t, "linux.auth", ev(0, "a")), sealed(t, "linux.auth", ev(time.Second, "b")), sealed(t, "linux.system", ev(2*time.Second, "c"))))
	ident, err := f.store.Identity(f.ctx)
	if err != nil || ident == "" {
		t.Fatalf("identity %q %v", ident, err)
	}
	horizon, xmax, err := f.store.Horizon(f.ctx)
	if err != nil || horizon == 0 || xmax < horizon {
		t.Fatalf("horizon %d xmax %d: %v", horizon, xmax, err)
	}
	all, err := f.store.BlocksAfter(f.ctx, 0, 0, xmax+1, logstore.ForwardFilter{}, 10)
	if err != nil || len(all) != 3 {
		t.Fatalf("%d blocks: %v", len(all), err)
	}
	for i := 1; i < len(all); i++ {
		if all[i].TxID < all[i-1].TxID || all[i].TxID == all[i-1].TxID && all[i].ID < all[i-1].ID {
			t.Fatalf("blocks out of order: %+v", all)
		}
	}
	if all[0].TxID == 0 || all[0].TxID >= xmax+1 {
		t.Fatalf("a block's transaction %d", all[0].TxID)
	}
	// After a position: the rest. A horizon at the first block's transaction
	// holds it back, as a transaction still running would.
	rest, _ := f.store.BlocksAfter(f.ctx, all[0].TxID, all[0].ID, xmax+1, logstore.ForwardFilter{}, 10)
	if len(rest) != 2 || rest[0].ID != all[1].ID {
		t.Fatalf("after the first block: %+v", rest)
	}
	if held, _ := f.store.BlocksAfter(f.ctx, 0, 0, all[0].TxID, logstore.ForwardFilter{}, 10); len(held) != 0 {
		t.Fatalf("blocks at or above the horizon were read: %d", len(held))
	}
	// Filters.
	if only, _ := f.store.BlocksAfter(f.ctx, 0, 0, xmax+1, logstore.ForwardFilter{Sources: []string{"linux.system"}}, 10); len(only) != 1 || only[0].Source != "linux.system" {
		t.Fatalf("source filter: %+v", only)
	}
	if none, _ := f.store.BlocksAfter(f.ctx, 0, 0, xmax+1, logstore.ForwardFilter{Organizations: []uuid.UUID{f.glob}}, 10); len(none) != 0 {
		t.Fatalf("organization filter: %+v", none)
	}
	otx, oid, _, ok, err := f.store.Oldest(f.ctx)
	if err != nil || !ok || otx != all[0].TxID || oid != all[0].ID {
		t.Fatalf("oldest %d %d %v %v", otx, oid, ok, err)
	}
	// The events the facts hold in a time range, for measuring a gap.
	n, err := f.store.EventsBetween(f.ctx, t0.Add(-time.Hour), t0.Add(2*time.Hour), nil)
	if err != nil || n != 3 {
		t.Fatalf("events between: %d %v", n, err)
	}
}

func TestPurgingADevicesLogsAndTheUsageOfTheStore(t *testing.T) {
	f := newFx(t)
	other := logstore.Device{ID: f.device(f.acme, f.hq, "pc2"), Organization: f.acme, Site: f.hq}
	f.ingest(f.device1(), batch(1, sealed(t, "linux.auth", ev(0, "a"), ev(time.Second, "b"))))
	f.ingest(other, batch(1, sealed(t, "linux.auth", ev(0, "c"))))
	use, err := f.store.Usage(f.ctx)
	if err != nil || len(use) != 1 || use[0].Organization != f.acme || use[0].Blocks != 2 || use[0].Total <= 0 || use[0].Day != use[0].Total {
		t.Fatalf("usage %+v %v", use, err)
	}
	blocks, events, err := f.store.PurgeDevice(f.ctx, f.dev)
	if err != nil || blocks != 1 || events != 2 {
		t.Fatalf("purged %d blocks and %d events: %v", blocks, events, err)
	}
	if n := f.count(`SELECT count(*) FROM log_blocks WHERE device_id = $1`, f.dev); n != 0 {
		t.Fatalf("%d blocks left", n)
	}
	if n := f.count(`SELECT count(*) FROM log_hourly_facts WHERE device_id = $1`, f.dev); n != 0 {
		t.Fatalf("%d facts left", n)
	}
	if n := f.count(`SELECT count(*) FROM log_blocks WHERE device_id = $1`, other.ID); n != 1 {
		t.Fatal("another device's logs were purged")
	}
	// The stream's position stays: a repeat of a block the agent still holds
	// is not stored again.
	if ack := f.ingest(f.device1(), batch(1, sealed(t, "linux.auth", ev(0, "a")))); ack.Seq != 1 {
		t.Fatalf("ack %+v", ack)
	}
	if n := f.count(`SELECT count(*) FROM log_blocks WHERE device_id = $1`, f.dev); n != 0 {
		t.Fatal("a repeat was stored after a purge")
	}
}

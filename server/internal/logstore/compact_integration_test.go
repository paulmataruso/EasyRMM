//go:build integration

package logstore_test

import (
	"fmt"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/logblock"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func TestCompactMergesSmallBlocksAndKeepsEveryEvent(t *testing.T) {
	f := newFleetFx(t)
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	// Thirty uploads of five events, as an agent makes every ten seconds.
	for i := range 30 {
		var evs []logblock.Event
		for j := range 5 {
			n := i*5 + j
			evs = append(evs, logblock.Event{Time: t0.Add(time.Duration(n) * 10 * time.Second), Level: "info", ID: "http",
				Message: fmt.Sprintf("GET /page%d from 10.0.0.%d", n, n%200), Fields: map[string]string{"client": fmt.Sprintf("10.0.0.%d", n%200)}})
		}
		f.ingest(f.device1(), batch(int64(i+10), sealed(t, "linux.nginx", evs...)))
	}
	if n := f.count(`SELECT count(*) FROM log_blocks WHERE source = 'linux.nginx'`); n != 30 {
		t.Fatalf("%d blocks before", n)
	}
	facts := f.count(`SELECT sum(events)::int FROM log_hourly_facts WHERE source = 'linux.nginx'`)

	// Blocks of the last two hours are left for later uploads to arrive.
	if n, err := f.store.Compact(f.ctx, time.Minute); err != nil || n != 30 {
		t.Fatalf("compact: %d, %v", n, err)
	}
	if n := f.count(`SELECT count(*) FROM log_blocks WHERE source = 'linux.nginx'`); n != 1 {
		t.Fatalf("%d blocks after: want 1 of 150 events", n)
	}
	if n := f.count(`SELECT event_count FROM log_blocks WHERE source = 'linux.nginx'`); n != 150 {
		t.Fatalf("the merged block holds %d events", n)
	}
	if n := f.count(`SELECT count(*) FROM log_blocks WHERE source = 'linux.nginx' AND bloom IS NOT NULL AND tx_id = 0 AND seq = 39`); n != 1 {
		t.Fatal("the merged block has no filter, was not made unforwardable, or lost the highest sequence number")
	}
	if got := f.count(`SELECT sum(events)::int FROM log_hourly_facts WHERE source = 'linux.nginx'`); got != facts {
		t.Fatalf("the hourly facts changed: %d to %d", facts, got)
	}
	// Running again finds nothing to do.
	if n, err := f.store.Compact(f.ctx, time.Minute); err != nil || n != 0 {
		t.Fatalf("second compact: %d, %v", n, err)
	}
	// A repeated upload of an old block is still a repeat.
	var evs []logblock.Event
	for j := range 5 {
		evs = append(evs, logblock.Event{Time: t0.Add(time.Duration(j) * 10 * time.Second), Level: "info", Message: "GET /page0"})
	}
	f.ingest(f.device1(), batch(1, sealed(t, "linux.nginx", evs...)))
	if n := f.count(`SELECT count(*) FROM log_blocks WHERE source = 'linux.nginx'`); n != 1 {
		t.Fatalf("a repeat was stored again: %d blocks", n)
	}

	// The device's own view and a search over the fleet find the same events.
	res, err := f.store.Read(f.ctx, super.Scope, f.dev, logstore.Query{Since: t0.Add(-time.Hour), Until: t0.Add(2 * time.Hour), Limit: 1000, Sources: []string{"linux.nginx"}}, true)
	if err != nil || len(res.Items) != 150 {
		t.Fatalf("read: %v %v", len(res.Items), err)
	}
	if got := f.search(super, logstore.FleetQuery{Text: "page77"}); got.Total != 1 {
		t.Fatalf("text search: %d", got.Total)
	}
	// The filter lets a search skip the block: nothing is opened for a word
	// the block does not hold, and the block is opened for one it does.
	if got := f.search(super, logstore.FleetQuery{Text: "no-such-word-zzqq"}); got.Total != 0 || got.BlocksTotal != 0 {
		t.Fatalf("a search for an absent word opened %d blocks", got.BlocksTotal)
	}
	if got := f.search(super, logstore.FleetQuery{Text: "page77"}); got.BlocksTotal != 1 {
		t.Fatalf("a search for a present word opened %d blocks", got.BlocksTotal)
	}
	// Application and system filters pick the block by its source.
	if got := f.search(super, logstore.FleetQuery{OS: "linux", Apps: []string{"nginx"}}); got.Total != 150 {
		t.Fatalf("application filter: %d", got.Total)
	}
	if got := f.search(super, logstore.FleetQuery{OS: "windows", Apps: []string{"nginx"}}); got.Total != 0 {
		t.Fatalf("operating system filter: %d", got.Total)
	}
	if got := f.search(super, logstore.FleetQuery{OS: "linux", Apps: []string{"bind"}}); got.Total != 0 {
		t.Fatalf("another application: %d", got.Total)
	}
}

func TestCompactLeavesRecentAndLargeBlocks(t *testing.T) {
	f := newFleetFx(t)
	now := time.Now().UTC()
	recent := func(i int) logblock.Event {
		return logblock.Event{Time: now.Add(-time.Duration(i) * time.Second), Level: "info", Message: fmt.Sprintf("recent %d", i)}
	}
	f.ingest(f.device1(), batch(1, sealed(t, "linux.nginx", recent(5)), sealed(t, "linux.nginx", recent(4))))
	if n, err := f.store.Compact(f.ctx, time.Minute); err != nil || n != 0 {
		t.Fatalf("a block of the last two hours was merged: %d, %v", n, err)
	}
	var big []logblock.Event
	for i := range 500 {
		big = append(big, ev(time.Duration(i)*time.Second, fmt.Sprintf("big %d", i)))
	}
	f.ingest(f.device1(), batch(10, sealed(t, "linux.big", big...), sealed(t, "linux.big", big...)))
	if n, err := f.store.Compact(f.ctx, time.Minute); err != nil || n != 0 {
		t.Fatalf("blocks of 500 events were merged: %d, %v", n, err)
	}
}

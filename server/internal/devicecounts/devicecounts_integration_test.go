//go:build integration

package devicecounts

import (
	"context"
	"log/slog"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// TestRecord covers the sweep: a switched-off computer is counted month after
// month, one that enrolled later is not counted earlier, and the month itself
// is marked once with when recording began.
func TestRecord(t *testing.T) {
	inst := testdb.New(t)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	exec := func(sql string, args ...any) {
		t.Helper()
		if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(ctx, sql, args...); return err }); err != nil {
			t.Fatal(err)
		}
	}
	text := func(sql string) string {
		t.Helper()
		var s string
		if err := inst.DB.ReadTx(ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(ctx, sql).Scan(&s) }); err != nil {
			t.Fatal(err)
		}
		return s
	}
	exec(`INSERT INTO organizations (name) VALUES ('Acme')`)
	exec(`INSERT INTO sites (organization_id, name) SELECT id, 'HQ' FROM organizations`)
	exec(`INSERT INTO devices (organization_id, site_id, name, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		SELECT organization_id, id, 'OFF', 'linux', sha256('a'), '2027-01-10Z', '2027-01-10Z' FROM sites`)

	r := New(inst.DB, slog.Default())
	for _, at := range []string{"2027-02-01T00:00:00Z", "2027-02-20T00:00:00Z", "2027-03-05T00:00:00Z", "2026-12-05T00:00:00Z"} {
		when, _ := time.Parse(time.RFC3339, at)
		r.now = func() time.Time { return when }
		if err := r.Record(ctx); err != nil {
			t.Fatal(err)
		}
	}
	got := text(`SELECT string_agg(month::text || ' ' || checked_in::text, ', ' ORDER BY month) FROM device_months`)
	if want := "2027-01-01 true, 2027-02-01 false, 2027-03-01 false"; got != want {
		t.Errorf("facts %q, want %q", got, want)
	}
	if got := text(`SELECT to_char(recorded_from AT TIME ZONE 'UTC', 'MM-DD') FROM device_count_months WHERE month = '2027-02-01'`); got != "02-01" {
		t.Errorf("recorded from %q", got)
	}

	// Run records at once and ends with its context.
	r.now = time.Now
	done := make(chan struct{})
	go func() { defer close(done); r.Run(ctx) }()
	month := Month(time.Now()).Format(time.DateOnly)
	for range 200 {
		if text(`SELECT count(*)::text FROM device_count_months WHERE month = '`+month+`'`) == "1" {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	cancel()
	<-done
	if Month(time.Date(2027, 1, 1, 0, 30, 0, 0, time.FixedZone("", 3600))) != time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC) {
		t.Error("months are UTC months")
	}
}

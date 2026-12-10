//go:build integration

package pkgmanagers

import (
	"context"
	"errors"
	"strconv"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type fakeEnsurer struct {
	mu      sync.Mutex
	calls   []uuid.UUID
	trigger []string
	fail    map[uuid.UUID]error
}

func (f *fakeEnsurer) EnsurePackageManagers(_ context.Context, c access.Caller, d uuid.UUID, trigger string) error {
	if !c.IsSystem() && trigger == "automatic" {
		panic("the sweep must run as the system")
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, d)
	f.trigger = append(f.trigger, trigger)
	return f.fail[d]
}

func (f *fakeEnsurer) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.calls)
}

// The sweep starts the step on Windows computers that are online and have an
// inventory, and not on Linux ones, offline ones or ones that do not need it;
// a computer that cannot take it is asked again at its due time, not at once.
func TestSweep(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	db := inst.DB
	exec := func(sql string, args ...any) (id uuid.UUID) {
		t.Helper()
		if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(ctx, sql, args...).Scan(&id) }); err != nil {
			t.Fatal(err)
		}
		return id
	}
	acme := exec(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	hq := exec(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, acme)
	device := func(name, platform string, online bool, managers string) uuid.UUID {
		id := exec(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
			VALUES ($1, $2, $3, $3, $4, decode(md5($3) || md5($3), 'hex'), now(), CASE WHEN $5 THEN now() ELSE now() - interval '1 day' END) RETURNING id`,
			acme, hq, name, platform, online)
		data := `{}`
		if managers != "" {
			data = `{"packageManagers": ` + managers + `}`
		}
		exec(`INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64), $2::jsonb) RETURNING device_id`, id, data)
		return id
	}
	good := `{"winget":{"present":true,"ok":true},"choco":{"present":true,"ok":true}}`
	bad := `{"winget":{"present":false,"ok":false,"reason":"Not installed."},"choco":{"present":true,"ok":true}}`
	fresh := device("NEW-WIN", "windows", true, "")
	broken := device("BROKEN-WIN", "windows", true, bad)
	fine := device("FINE-WIN", "windows", true, good)
	device("OFF-WIN", "windows", false, "")
	device("LNX", "linux", true, "")
	refused := device("OLD-AGENT-WIN", "windows", true, "")

	fe := &fakeEnsurer{fail: map[uuid.UUID]error{refused: errors.New("too old")}}
	now := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)
	s := New(db, fe, nil)
	s.now = func() time.Time { return now }

	if err := s.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	got := map[uuid.UUID]bool{}
	for _, d := range fe.calls {
		got[d] = true
	}
	if len(fe.calls) != 3 || !got[fresh] || !got[broken] || !got[refused] || got[fine] {
		t.Fatalf("started on %d computers: %v (the one that works already needs nothing)", len(fe.calls), fe.calls)
	}
	// Asked once, then left alone until due: the same sweep again starts nothing.
	fe.calls = nil
	if err := s.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	if len(fe.calls) != 0 {
		t.Fatalf("a second sweep started the step on %d computers at once", len(fe.calls))
	}
	// Seven hours on: the one with a manager that does not work is due again;
	// the one that works and the unreported ones are not (weekly).
	now = now.Add(7 * time.Hour)
	if err := s.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	if len(fe.calls) != 1 || fe.calls[0] != broken {
		t.Fatalf("after 7 hours the step started on %v, want only the computer that needs it", fe.calls)
	}
	// Eight days on: every one that is online is due for its weekly renewal.
	fe.calls = nil
	now = now.Add(8 * 24 * time.Hour)
	if err := s.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	if len(fe.calls) != 4 {
		t.Fatalf("after 8 days the step started on %d computers, want 4", len(fe.calls))
	}

	// The count starts over when the computer works again.
	var attempts int
	read := func(id uuid.UUID) int {
		_ = db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `SELECT attempts FROM device_package_manager_attempts WHERE device_id = $1`, id).Scan(&attempts)
		})
		return attempts
	}
	if read(broken) < 2 {
		t.Fatalf("attempts = %d", read(broken))
	}
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE device_inventory SET data = jsonb_build_object('packageManagers', $2::jsonb) WHERE device_id = $1`, broken, good)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	fe.calls = nil
	if err := s.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	if read(broken) != 0 {
		t.Fatalf("attempts after it worked = %d", read(broken))
	}

	// The button: starts at once, whatever the schedule says.
	fe.calls, fe.trigger = nil, nil
	if err := s.Repair(ctx, access.System("test"), fine); err != nil {
		t.Fatal(err)
	}
	if len(fe.calls) != 1 || fe.trigger[0] != "repair" {
		t.Fatalf("repair: %v %v", fe.calls, fe.trigger)
	}
}

// The sweep starts the step on a bounded number of computers at a time.
func TestSweepIsBounded(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	db := inst.DB
	var org, site uuid.UUID
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`).Scan(&org); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org).Scan(&site); err != nil {
			return err
		}
		for i := range perSweep + 10 {
			var id uuid.UUID
			if err := tx.QueryRow(ctx, `INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_online_until)
				VALUES ($1, $2, 'w' || $3::text, 'w' || $3::text, 'windows', decode(md5('w' || $3::text) || md5('w' || $3::text), 'hex'), now(), now() + interval '1 hour') RETURNING id`,
				org, site, strconv.Itoa(i)).Scan(&id); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64), '{}')`, id); err != nil {
				return err
			}
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	fe := &fakeEnsurer{}
	s := New(db, fe, nil)
	if err := s.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	if len(fe.calls) != perSweep {
		t.Fatalf("one sweep started %d, want %d", len(fe.calls), perSweep)
	}
	if err := s.Sweep(ctx); err != nil {
		t.Fatal(err)
	}
	if len(fe.calls) != perSweep+10 {
		t.Fatalf("two sweeps started %d, want %d", len(fe.calls), perSweep+10)
	}
}

// The sweep loop runs by itself on the server that holds the lock and stops with its context; a repair that cannot
// start is the caller's error and leaves the schedule alone.
func TestRunAndRepairFailure(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	db := inst.DB
	var dev uuid.UUID
	if err := db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var org, site uuid.UUID
		if err := tx.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`).Scan(&org); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org).Scan(&site); err != nil {
			return err
		}
		if err := tx.QueryRow(ctx, `INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
			VALUES ($1, $2, 'w', 'w', 'windows', decode(md5('w') || md5('w'), 'hex'), now(), now()) RETURNING id`, org, site).Scan(&dev); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64), '{}')`, dev)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	fe := &fakeEnsurer{}
	s := New(db, fe, nil)
	oldFirst, oldEvery := firstSweep, sweepEvery
	firstSweep, sweepEvery = 10*time.Millisecond, 50*time.Millisecond
	t.Cleanup(func() { firstSweep, sweepEvery = oldFirst, oldEvery })
	rctx, cancel := context.WithCancel(ctx)
	done := make(chan struct{})
	go func() { s.Run(rctx); close(done) }()
	for i := 0; i < 200 && fe.count() == 0; i++ {
		time.Sleep(50 * time.Millisecond)
	}
	cancel()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("the sweep loop did not stop")
	}
	if len(fe.calls) != 1 || fe.calls[0] != dev {
		t.Fatalf("the loop started the step %d times", len(fe.calls))
	}

	// A repair that cannot start is an error and does not move the schedule.
	boom := errors.New("not a Windows computer")
	fe.fail = map[uuid.UUID]error{dev: boom}
	var before time.Time
	_ = db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT attempted_at FROM device_package_manager_attempts WHERE device_id = $1`, dev).Scan(&before)
	})
	if err := s.Repair(ctx, access.System("test"), dev); !errors.Is(err, boom) {
		t.Fatalf("repair: %v", err)
	}
	var after time.Time
	_ = db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT attempted_at FROM device_package_manager_attempts WHERE device_id = $1`, dev).Scan(&after)
	})
	if !after.Equal(before) {
		t.Fatalf("a failed repair moved the schedule: %v -> %v", before, after)
	}
}

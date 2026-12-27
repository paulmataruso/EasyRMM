//go:build integration

package database_test

import (
	"context"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/stdlib"
	"github.com/pressly/goose/v3"

	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/migrations"
)

// TestAlertHistoryMigrationGoesDownAndUp: the alert history log (00241) goes
// down with a detached alert held, which the older schema cannot keep, and
// up again with its organization's foreign key.
func TestAlertHistoryMigrationGoesDownAndUp(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	cfg, err := pgx.ParseConfig(inst.SuperDSN)
	if err != nil {
		t.Fatal(err)
	}
	cfg.RuntimeParams["role"] = "easyrmm_owner"
	sqlDB := stdlib.OpenDB(*cfg)
	t.Cleanup(func() { _ = sqlDB.Close() })
	provider, err := goose.NewProvider(goose.DialectPostgres, sqlDB, migrations.FS)
	if err != nil {
		t.Fatal(err)
	}
	super, err := pgx.Connect(ctx, inst.SuperDSN)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = super.Close(context.Background()) })
	exec := func(q string) {
		t.Helper()
		if _, err := super.Exec(ctx, q); err != nil {
			t.Fatalf("%s: %v", q, err)
		}
	}
	count := func(q string) int {
		t.Helper()
		var n int
		if err := super.QueryRow(ctx, q).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	const cascade = `SELECT count(*) FROM pg_constraint WHERE conrelid = 'alerts'::regclass AND contype = 'f'
		AND confrelid = 'organizations'::regclass AND confdeltype = 'c'`
	const kept = `SELECT count(*) FROM alerts WHERE name = 'kept'`

	exec(`SELECT set_config('easyrmm.scope_all', 'on', false)`)
	exec(`INSERT INTO organizations (name) VALUES ('Acme')`)
	exec(`INSERT INTO sites (organization_id, name) SELECT id, 'HQ' FROM organizations WHERE name = 'Acme'`)
	exec(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at)
		SELECT o.id, s.id, 'pc', 'pc', 'linux', decode(md5(random()::text) || md5(random()::text), 'hex'), now()
		FROM organizations o JOIN sites s ON s.organization_id = o.id WHERE o.name = 'Acme'`)
	exec(`INSERT INTO alerts (device_id, name, kind, minutes, severity, value, last_value)
		SELECT id, 'kept', 'disk', 5, 'critical', 97, 97 FROM devices WHERE name = 'pc'`)
	exec(`DELETE FROM devices WHERE name = 'pc'`)
	if count(kept) != 1 || count(cascade) != 1 {
		t.Fatalf("after up: %d kept alerts, %d cascading organization keys", count(kept), count(cascade))
	}

	var before int64 = -1
	for _, src := range provider.ListSources() {
		if strings.Contains(src.Path, "_alert_history.sql") {
			before = src.Version - 1
		}
	}
	if before < 0 {
		t.Fatal("the migration is not in the sources")
	}
	if _, err := provider.DownTo(ctx, before); err != nil {
		t.Fatalf("down: %v", err)
	}
	if count(kept) != 0 || count(cascade) != 0 {
		t.Fatalf("after down: %d kept alerts, %d cascading organization keys", count(kept), count(cascade))
	}
	if _, err := provider.Up(ctx); err != nil {
		t.Fatalf("up again: %v", err)
	}
	if count(cascade) != 1 {
		t.Fatal("up again: no cascading organization key")
	}
}

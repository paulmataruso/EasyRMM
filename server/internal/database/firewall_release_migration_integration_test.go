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

// The migrations of the firewall release (credential kinds, device changes, the Linux firewall's drop-down columns)
// go down to the database as rc.22 left it, with data in place, and up again.
func TestFirewallReleaseMigrationsGoDownAndUp(t *testing.T) {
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
	count := func(q string) int {
		t.Helper()
		var n int
		if err := super.QueryRow(ctx, q).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	const objects = `SELECT (SELECT count(*) FROM information_schema.tables WHERE table_name = 'device_changes')
		+ (SELECT count(*) FROM information_schema.columns WHERE table_name = 'linux_firewall_snapshots' AND column_name IN ('zones', 'services', 'interfaces', 'ssh_ports'))`
	if got := count(objects); got != 5 {
		t.Fatalf("after up: %d objects, want 5", got)
	}
	var before int64 = -1
	for _, src := range provider.ListSources() {
		if strings.Contains(src.Path, "_credential_kinds_keys.sql") {
			before = src.Version - 1
		}
	}
	if before < 0 {
		t.Fatal("the credential kinds migration is not in the sources")
	}
	if _, err := super.Exec(ctx, `SELECT set_config('easyrmm.scope_all', 'on', false)`); err != nil {
		t.Fatal(err)
	}
	if _, err := super.Exec(ctx, `WITH o AS (INSERT INTO organizations (name) VALUES ('Acme') RETURNING id)
		INSERT INTO credentials (organization_id, name, kind) SELECT id, 'ssh', 'ssh_key' FROM o`); err != nil {
		t.Fatalf("a new kind was refused after up: %v", err)
	}
	if _, err := provider.DownTo(ctx, before); err != nil {
		t.Fatalf("down: %v", err)
	}
	if got := count(objects); got != 0 {
		t.Fatalf("after down: %d objects, want 0", got)
	}
	if got := count(`SELECT count(*) FROM credentials WHERE kind = 'ssh_key'`); got != 0 {
		t.Fatalf("after down: %d keys of the new kind", got)
	}
	if _, err := super.Exec(ctx, `INSERT INTO credentials (organization_id, name, kind) SELECT id, 'x', 'ssh_key' FROM organizations LIMIT 1`); err == nil {
		t.Fatal("after down: a new kind was accepted by the old check")
	}
	if _, err := provider.Up(ctx); err != nil {
		t.Fatalf("up again: %v", err)
	}
	if got := count(objects); got != 5 {
		t.Fatalf("after up again: %d objects, want 5", got)
	}
}

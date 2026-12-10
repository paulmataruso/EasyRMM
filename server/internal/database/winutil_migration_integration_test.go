//go:build integration

package database_test

import (
	"context"
	"testing"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/stdlib"
	"github.com/pressly/goose/v3"

	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/migrations"
)

// The WinUtil migration (ADR-0107) adds device_winutil_items and the job kind winutil. Down takes the table away, removes the
// jobs of the kind, and puts the kind lists back; up makes them again. The integrator renumbers the file, so the test goes by
// what the migration makes.
func TestWinUtilMigrationDownAndUp(t *testing.T) {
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
	present := func() (table, kind bool) {
		if err := super.QueryRow(ctx, `SELECT to_regclass('public.device_winutil_items') IS NOT NULL`).Scan(&table); err != nil {
			t.Fatal(err)
		}
		if err := super.QueryRow(ctx, `SELECT pg_get_constraintdef(oid) LIKE '%''winutil''%' FROM pg_constraint WHERE conname = 'jobs_kind_check'`).Scan(&kind); err != nil {
			t.Fatal(err)
		}
		return
	}
	if tb, k := present(); !tb || !k {
		t.Fatalf("a fresh database lacks the table (%v) or the kind (%v)", tb, k)
	}
	// Row level security is on, forced, and the application's role sees only its scope.
	var rls, forced bool
	if err := super.QueryRow(ctx, `SELECT relrowsecurity, relforcerowsecurity FROM pg_class WHERE relname = 'device_winutil_items'`).Scan(&rls, &forced); err != nil || !rls || !forced {
		t.Fatalf("row level security: %v %v %v", rls, forced, err)
	}
	var newest int64
	if err := super.QueryRow(ctx, `SELECT max(version_id) FROM goose_db_version`).Scan(&newest); err != nil {
		t.Fatal(err)
	}
	// The integrator renumbers 99600_winutil.sql: change this with it.
	const winutilVersion = 99600
	if newest < winutilVersion {
		t.Fatalf("newest %d is below the WinUtil migration", newest)
	}
	// Step down to just before the WinUtil migration: the version below it that exists.
	var below int64
	if err := super.QueryRow(ctx, `SELECT coalesce(max(version_id), 0) FROM goose_db_version WHERE version_id < $1 AND is_applied`, winutilVersion).Scan(&below); err != nil {
		t.Fatal(err)
	}
	if _, err := provider.DownTo(ctx, below); err != nil {
		t.Fatalf("down to %d: %v", below, err)
	}
	if tb, k := present(); tb || k {
		t.Fatalf("after down the table is %v and the kind %v", tb, k)
	}
	if _, err := provider.Up(ctx); err != nil {
		t.Fatalf("up again: %v", err)
	}
	if tb, k := present(); !tb || !k {
		t.Fatalf("after up the table is %v and the kind %v", tb, k)
	}
}

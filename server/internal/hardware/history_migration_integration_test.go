//go:build integration

package hardware_test

import (
	"context"
	"testing"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/stdlib"
	"github.com/pressly/goose/v3"

	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/migrations"
)

// The history migration (92201) goes down and up again: the tables it makes
// go, and up again restores them and the kinds a hardware item may be.
func TestHistoryMigrationGoesDownAndUp(t *testing.T) {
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
	count := func(sql string) (n int) {
		t.Helper()
		if err := super.QueryRow(ctx, sql).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	const tables = `SELECT count(*) FROM information_schema.tables
		WHERE table_name IN ('device_hardware_item_samples', 'device_hardware_read_requests')`
	const kinds = `SELECT count(*) FROM pg_constraint WHERE conname = 'device_hardware_items_kind_check' AND pg_get_constraintdef(oid) LIKE '%psu%'`
	if count(tables) != 2 || count(kinds) != 1 {
		t.Fatal("the tables and kinds are not there after the migrations")
	}
	if _, err := provider.ApplyVersion(ctx, 92201, false); err != nil {
		t.Fatal(err)
	}
	if count(tables) != 0 || count(kinds) != 0 {
		t.Error("the tables or the kinds stay after going down")
	}
	if _, err := provider.ApplyVersion(ctx, 92201, true); err != nil {
		t.Fatal(err)
	}
	if count(tables) != 2 || count(kinds) != 1 {
		t.Error("the tables and kinds are not back after going up")
	}
}

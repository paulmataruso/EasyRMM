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

// The degradation policies (93101) and the self-test job kind (93102) go down
// and up again.
func TestDegradationAndSelfTestMigrationsGoDownAndUp(t *testing.T) {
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
	const policies = `SELECT count(*) FROM alert_policies WHERE kind IN ('battery_falling', 'disk_wear_rising', 'disk_errors_rising')`
	const enabled = `SELECT count(*) FROM alert_policies WHERE kind = 'disk_errors_rising' AND enabled`
	const kind = `SELECT count(*) FROM pg_constraint WHERE conname = 'jobs_kind_check' AND pg_get_constraintdef(oid) LIKE '%disk_selftest%'`
	if count(policies) != 3 || count(enabled) != 1 || count(kind) != 1 {
		t.Fatal("the policies and the kind are not there after the migrations")
	}
	for _, v := range []int64{93102, 93101} {
		if _, err := provider.ApplyVersion(ctx, v, false); err != nil {
			t.Fatalf("down %d: %v", v, err)
		}
	}
	if count(policies) != 0 || count(kind) != 0 {
		t.Error("the policies or the kind stay after going down")
	}
	for _, v := range []int64{93101, 93102} {
		if _, err := provider.ApplyVersion(ctx, v, true); err != nil {
			t.Fatalf("up %d: %v", v, err)
		}
	}
	if count(policies) != 3 || count(kind) != 1 {
		t.Error("the policies and the kind are not back after going up")
	}
}

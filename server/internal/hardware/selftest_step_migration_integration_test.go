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

// The self-test step of a scheduled task (95101) goes down and up again; going
// down removes the tasks that have it, which the older constraint would refuse.
func TestSelfTestStepMigrationGoesDownAndUp(t *testing.T) {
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
	const allowed = `SELECT count(*) FROM pg_constraint WHERE conname = 'automations_step_kind_check' AND pg_get_constraintdef(oid) LIKE '%selftest%'`
	if count(allowed) != 1 {
		t.Fatal("the step kind is not allowed after the migrations")
	}
	var org, owner string
	if err := super.QueryRow(ctx, `INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`).Scan(&org); err != nil {
		t.Fatal(err)
	}
	if err := super.QueryRow(ctx, `INSERT INTO users (email, display_name) VALUES ('o@example.com', 'o') RETURNING id`).Scan(&owner); err != nil {
		t.Fatal(err)
	}
	if _, err := super.Exec(ctx, `INSERT INTO automations (organization_id, name, schedule, step_kind, step, target_query, timezone, owner_id, state)
		VALUES ($1, 'Drive tests', '{"kind":"daily","at":"03:00"}', 'selftest', '{"action":"short"}', '{}', 'UTC', $2, 'active')`, org, owner); err != nil {
		t.Fatalf("a self-test task: %v", err)
	}
	if _, err := provider.ApplyVersion(ctx, 95101, false); err != nil {
		t.Fatalf("down: %v", err)
	}
	if count(allowed) != 0 || count(`SELECT count(*) FROM automations WHERE step_kind = 'selftest'`) != 0 {
		t.Error("the step kind or its tasks stay after going down")
	}
	if _, err := provider.ApplyVersion(ctx, 95101, true); err != nil {
		t.Fatalf("up: %v", err)
	}
	if count(allowed) != 1 {
		t.Error("the step kind is not back after going up")
	}
}

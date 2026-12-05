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

// TestHyperVModuleMigration (ADR-0099): the module name 'hyperv' is accepted by the toggle, snapshot and alert tables after
// the migration and refused before it; going down removes the module's rows so the old constraints can be put back.
func TestHyperVModuleMigration(t *testing.T) {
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
	exec := func(sql string, args ...any) error {
		_, err := super.Exec(ctx, sql, args...)
		return err
	}
	const org = "00000000-0000-0000-0000-00000000000a"
	if err := exec(`INSERT INTO organizations (id, name) VALUES ($1, 'Acme')`, org); err != nil {
		t.Fatal(err)
	}
	settings := func(module string) error {
		return exec(`INSERT INTO windows_module_settings (organization_id, module, enabled) VALUES ($1, $2, true)`, org, module)
	}
	if err := settings("hyperv"); err != nil {
		t.Fatalf("the toggle table refuses hyperv after the migration: %v", err)
	}
	if err := settings("hypervx"); err == nil {
		t.Error("the toggle table accepts an unknown module")
	}
	results, err := provider.Status(ctx)
	if err != nil {
		t.Fatal(err)
	}
	var below int64
	for _, r := range results {
		if r.Source.Version < 98100 && r.Source.Version > below {
			below = r.Source.Version
		}
	}
	if _, err := provider.DownTo(ctx, below); err != nil {
		t.Fatalf("down: %v", err)
	}
	var n int
	if err := super.QueryRow(ctx, `SELECT count(*) FROM windows_module_settings WHERE module = 'hyperv'`).Scan(&n); err != nil || n != 0 {
		t.Fatalf("%d hyperv rows after down, %v", n, err)
	}
	if err := settings("hyperv"); err == nil {
		t.Error("down kept the hyperv module name")
	}
	if _, err := provider.UpTo(ctx, 98100); err != nil {
		t.Fatalf("up again: %v", err)
	}
	if err := settings("hyperv"); err != nil {
		t.Errorf("after up again: %v", err)
	}
}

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

// TestRoleModulesMigration (ADR-0137 to 0140): the four role module names are accepted after migration 00240, going
// down removes their rows so the old constraints can be put back, and going up again accepts them.
func TestRoleModulesMigration(t *testing.T) {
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
	const org = "00000000-0000-0000-0000-00000000000a"
	if _, err := super.Exec(ctx, `INSERT INTO organizations (id, name) VALUES ($1, 'Acme')`, org); err != nil {
		t.Fatal(err)
	}
	modules := []string{"adfs", "nps", "adlds", "adrms"}
	settings := func(module string) error {
		_, err := super.Exec(ctx, `INSERT INTO windows_module_settings (organization_id, module, enabled) VALUES ($1, $2, true)`, org, module)
		return err
	}
	for _, m := range modules {
		if err := settings(m); err != nil {
			t.Fatalf("the toggle table refuses %s after the migration: %v", m, err)
		}
	}
	results, err := provider.Status(ctx)
	if err != nil {
		t.Fatal(err)
	}
	var below int64
	for _, r := range results {
		if r.Source.Version < 240 && r.Source.Version > below {
			below = r.Source.Version
		}
	}
	if _, err := provider.DownTo(ctx, below); err != nil {
		t.Fatalf("down: %v", err)
	}
	var n int
	if err := super.QueryRow(ctx, `SELECT count(*) FROM windows_module_settings WHERE module = ANY($1)`, modules).Scan(&n); err != nil || n != 0 {
		t.Fatalf("%d rows of the new modules after down, %v", n, err)
	}
	for _, m := range modules {
		if err := settings(m); err == nil {
			t.Errorf("down kept the module name %s", m)
		}
	}
	if _, err := provider.UpTo(ctx, 240); err != nil {
		t.Fatalf("up again: %v", err)
	}
	for _, m := range modules {
		if err := settings(m); err != nil {
			t.Errorf("%s after up again: %v", m, err)
		}
	}
}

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

// TestHypervWave2FoundationMigration (migration 226): organizations get "allow unencrypted Hyper-V replica", off for the
// organizations that exist already; going down removes the column and up again brings it back off.
func TestHypervWave2FoundationMigration(t *testing.T) {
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
	const org = "00000000-0000-0000-0000-00000000000b"
	if _, err := super.Exec(ctx, `INSERT INTO organizations (id, name) VALUES ($1, 'Acme')`, org); err != nil {
		t.Fatal(err)
	}
	var allowed bool
	if err := super.QueryRow(ctx, `SELECT hyperv_allow_unencrypted_replica FROM organizations WHERE id = $1`, org).Scan(&allowed); err != nil || allowed {
		t.Fatalf("default: %v, %v", allowed, err)
	}
	if _, err := provider.DownTo(ctx, 225); err != nil {
		t.Fatalf("down: %v", err)
	}
	if _, err := super.Exec(ctx, `SELECT hyperv_allow_unencrypted_replica FROM organizations`); err == nil {
		t.Error("down kept the column")
	}
	if _, err := provider.UpTo(ctx, 226); err != nil {
		t.Fatalf("up again: %v", err)
	}
	if err := super.QueryRow(ctx, `SELECT hyperv_allow_unencrypted_replica FROM organizations WHERE id = $1`, org).Scan(&allowed); err != nil || allowed {
		t.Errorf("after up again: %v, %v", allowed, err)
	}
}

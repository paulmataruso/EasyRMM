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

// Migration 00204 makes hyperv_guests, which the console's open path reads. From rc.27's newest (00203) it adds the table;
// down takes it away; up makes it again.
func TestHyperVGuestsMigrationFrom00203(t *testing.T) {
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
	exists := func() bool {
		var ok bool
		if err := super.QueryRow(ctx, `SELECT to_regclass('public.hyperv_guests') IS NOT NULL`).Scan(&ok); err != nil {
			t.Fatal(err)
		}
		return ok
	}
	if !exists() {
		t.Fatal("hyperv_guests is missing on a fresh database")
	}
	if _, err := provider.DownTo(ctx, 203); err != nil {
		t.Fatalf("down to 203: %v", err)
	}
	if exists() {
		t.Fatal("hyperv_guests is still there at 00203")
	}
	if _, err := provider.UpTo(ctx, 204); err != nil {
		t.Fatalf("up from 203: %v", err)
	}
	if !exists() {
		t.Fatal("hyperv_guests is missing after 00203 to 00204")
	}
}

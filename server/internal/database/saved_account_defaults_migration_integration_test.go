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

// TestSavedAccountDefaultsMigration (migration 236, ADR-0126): the one account each slot had becomes its default; a slot
// then holds several accounts with different labels and one default; going down keeps each slot's default only.
func TestSavedAccountDefaultsMigration(t *testing.T) {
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
	exec := func(sql string) {
		t.Helper()
		if _, err := super.Exec(ctx, sql); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := provider.DownTo(ctx, 235); err != nil {
		t.Fatalf("down: %v", err)
	}
	const org = "00000000-0000-0000-0000-00000000000b"
	insert := `INSERT INTO saved_accounts (organization_id, level, purpose, scope, label, username, sealed_password)
		VALUES ('` + org + `', 'organization', 'guest', 'shared', `
	exec(`INSERT INTO organizations (id, name) VALUES ('` + org + `', 'Acme')`)
	exec(insert + `'first', 'a', 'x')`)
	if _, err := provider.UpTo(ctx, 236); err != nil {
		t.Fatalf("up: %v", err)
	}
	var isDefault bool
	if err := super.QueryRow(ctx, `SELECT is_default FROM saved_accounts WHERE label = 'first'`).Scan(&isDefault); err != nil || !isDefault {
		t.Fatalf("the account there was is not the default: %v %v", isDefault, err)
	}
	exec(insert + `'second', 'b', 'x')`)
	if err := super.QueryRow(ctx, `SELECT is_default FROM saved_accounts WHERE label = 'second'`).Scan(&isDefault); err != nil || isDefault {
		t.Fatalf("a new row is a default: %v %v", isDefault, err)
	}
	if _, err := super.Exec(ctx, insert+`'SECOND', 'c', 'x')`); err == nil {
		t.Error("a label was taken twice in one slot")
	}
	if _, err := super.Exec(ctx, `UPDATE saved_accounts SET is_default = true WHERE label = 'second'`); err == nil {
		t.Error("a slot took two defaults")
	}
	if _, err := provider.DownTo(ctx, 235); err != nil {
		t.Fatalf("down with several accounts: %v", err)
	}
	var left string
	if err := super.QueryRow(ctx, `SELECT string_agg(label, ',') FROM saved_accounts`).Scan(&left); err != nil || left != "first" {
		t.Errorf("after going down: %q %v", left, err)
	}
	var forced bool
	if err := super.QueryRow(ctx, `SELECT relforcerowsecurity FROM pg_class WHERE relname = 'saved_accounts'`).Scan(&forced); err != nil || !forced {
		t.Errorf("row security is not forced after going down: %v %v", forced, err)
	}
	if _, err := provider.UpTo(ctx, 236); err != nil {
		t.Fatalf("up again: %v", err)
	}
}

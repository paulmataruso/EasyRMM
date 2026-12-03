//go:build integration

package database_test

import (
	"context"
	"testing"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/stdlib"
	"github.com/pressly/goose/v3"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/migrations"
)

// TestBuiltinScriptsMigration takes 00121 (ADR-0094) up and down over
// scripts kept before it: they come out as the installation's own, without
// a category; a built-in script is at the shared level and has a key no
// other has; names repeat among built-in scripts and between a built-in
// script and an own one, and still not among the installation's own; a
// changed category is an edit; the server's role reads and writes the new
// columns; and down removes the built-in scripts with the columns, keeping
// the rest and the old rule for names.
func TestBuiltinScriptsMigration(t *testing.T) {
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
	must := func(sql string, args ...any) {
		t.Helper()
		if _, err := super.Exec(ctx, sql, args...); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
	}
	refused := func(sql string) {
		t.Helper()
		if _, err := super.Exec(ctx, sql); err == nil {
			t.Errorf("accepted: %s", sql)
		}
	}
	str := func(sql string) string {
		t.Helper()
		var s string
		if err := super.QueryRow(ctx, sql).Scan(&s); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
		return s
	}
	const (
		org  = "00000000-0000-0000-0000-00000000000a"
		site = "00000000-0000-0000-0000-00000000000b"
	)

	if _, err := provider.DownTo(ctx, 120); err != nil {
		t.Fatal(err)
	}
	must(`INSERT INTO organizations (id, name) VALUES ($1, 'Acme')`, org)
	must(`INSERT INTO sites (id, organization_id, name) VALUES ($1, $2, 'HQ')`, site, org)
	must(`INSERT INTO scripts (name, shell, body) VALUES ('Disk usage', 'bash', 'df -h')`)
	must(`INSERT INTO scripts (organization_id, name, shell, body) VALUES ($1, 'Disk usage', 'bash', 'df')`, org)
	refused(`INSERT INTO scripts (name, shell, body) VALUES ('DISK USAGE', 'sh', 'df')`)

	if _, err := provider.UpTo(ctx, 121); err != nil {
		t.Fatal(err)
	}
	if got := str(`SELECT string_agg((builtin_key IS NULL)::text || ':' || category, ',') FROM scripts`); got != "true:,true:" {
		t.Errorf("scripts kept from before: %s", got)
	}
	// A built-in script: shared, with a key of its own.
	must(`INSERT INTO scripts (builtin_key, name, shell, body, category) VALUES ('win.disk.space-check', 'Disk space check', 'powershell', 'x', 'Disk and storage')`)
	refused(`INSERT INTO scripts (builtin_key, name, shell, body) VALUES ('win.disk.space-check', 'Another name', 'powershell', 'x')`)
	refused(`INSERT INTO scripts (builtin_key, name, shell, body) VALUES ('', 'No key', 'powershell', 'x')`)
	refused(`INSERT INTO scripts (builtin_key, name, shell, body) VALUES (repeat('k', 121), 'Long key', 'powershell', 'x')`)
	refused(`INSERT INTO scripts (builtin_key, organization_id, name, shell, body) VALUES ('win.org.script', '` + org + `', 'In an organization', 'powershell', 'x')`)
	refused(`INSERT INTO scripts (builtin_key, organization_id, site_id, name, shell, body) VALUES ('win.site.script', '` + org + `', '` + site + `', 'In a site', 'powershell', 'x')`)
	refused(`UPDATE scripts SET organization_id = '` + org + `' WHERE builtin_key = 'win.disk.space-check'`)
	// Names: free among built-in scripts and against the installation's own,
	// unique as before among the installation's own at one level.
	must(`INSERT INTO scripts (builtin_key, name, shell, body) VALUES ('linux.disk.space-check', 'Disk space check', 'bash', 'x')`)
	must(`INSERT INTO scripts (builtin_key, name, shell, body) VALUES ('linux.disk.usage', 'Disk usage', 'bash', 'x')`)
	must(`INSERT INTO scripts (name, shell, body) VALUES ('Disk space check', 'bash', 'x')`)
	refused(`INSERT INTO scripts (name, shell, body) VALUES ('disk space check', 'sh', 'x')`)
	refused(`INSERT INTO scripts (name, shell, body) VALUES ('DISK USAGE', 'sh', 'df')`)
	refused(`INSERT INTO scripts (organization_id, name, shell, body) VALUES ('` + org + `', 'disk usage', 'sh', 'df')`)
	// A category has at most 60 characters, and changing it is an edit.
	refused(`UPDATE scripts SET category = repeat('c', 61) WHERE name = 'Disk usage' AND organization_id IS NULL AND builtin_key IS NULL`)
	must(`UPDATE scripts SET updated_at = now() - interval '1 day'`)
	must(`UPDATE scripts SET category = repeat('c', 60) WHERE name = 'Disk usage' AND organization_id IS NULL AND builtin_key IS NULL`)
	must(`UPDATE scripts SET updated_by = NULL`)
	if got := str(`SELECT count(*)::text FROM scripts WHERE updated_at > now() - interval '1 hour'`); got != "1" {
		t.Errorf("scripts a changed category touched: %s", got)
	}
	// The server's role reads and writes the new columns of shared rows at
	// platform scope, and reads them at any scope.
	if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO scripts (builtin_key, name, shell, body, category) VALUES ('linux.network.ping', 'Ping', 'bash', 'x', 'Network')`)
		return err
	}); err != nil {
		t.Errorf("the server's role, writing a built-in script: %v", err)
	}
	var seen int
	if err := inst.DB.ReadTx(ctx, database.Scope{}, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM scripts WHERE builtin_key IS NOT NULL AND category <> ''`).Scan(&seen)
	}); err != nil || seen != 2 {
		t.Errorf("built-in scripts a scope without organizations reads: %d %v", seen, err)
	}

	// Down: the built-in scripts go, the installation's own stay, and a name
	// is unique at its level again.
	if _, err := provider.DownTo(ctx, 120); err != nil {
		t.Fatal(err)
	}
	if got := str(`SELECT string_agg(name || ':' || shell, ',' ORDER BY name, organization_id NULLS FIRST) FROM scripts`); got != "Disk space check:bash,Disk usage:bash,Disk usage:bash" {
		t.Errorf("scripts after down: %s", got)
	}
	if got := str(`SELECT count(*)::text FROM information_schema.columns WHERE table_name = 'scripts' AND column_name IN ('builtin_key', 'category')`); got != "0" {
		t.Errorf("columns left after down: %s", got)
	}
	refused(`INSERT INTO scripts (name, shell, body) VALUES ('DISK USAGE', 'sh', 'df')`)
	// An edit still counts as one, and nothing else does.
	must(`UPDATE scripts SET updated_at = now() - interval '1 day'`)
	must(`UPDATE scripts SET body = 'df -hT' WHERE name = 'Disk space check'`)
	if got := str(`SELECT count(*)::text FROM scripts WHERE updated_at > now() - interval '1 hour'`); got != "1" {
		t.Errorf("scripts an edit touched after down: %s", got)
	}

	// And up again, as an upgrade tried a second time would.
	if _, err := provider.Up(ctx); err != nil {
		t.Fatal(err)
	}
	if got := str(`SELECT count(*)::text FROM scripts WHERE builtin_key IS NULL AND category = ''`); got != "3" {
		t.Errorf("scripts after up again: %s", got)
	}
}

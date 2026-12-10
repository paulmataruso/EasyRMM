//go:build integration

package database_test

import (
	"context"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/stdlib"
	"github.com/pressly/goose/v3"

	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/migrations"
)

// The migrations of 1.0.0-rc.36 (00210 to 00216) were written on seven branches; several rewrite the job kind lists. This takes the
// whole chain down to 00209 and up again, and checks after each step that the lists hold exactly the kinds the applied
// migrations add, so one branch's list can never drop another's kind.
func TestRC36MigrationChainGoesDownAndUp(t *testing.T) {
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

	constraint := func(name string) string {
		var def string
		if err := super.QueryRow(ctx, `SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = $1 AND conrelid = 'jobs'::regclass`, name).Scan(&def); err != nil {
			t.Fatalf("constraint %s: %v", name, err)
		}
		return def
	}
	has := func(def, kind string) bool { return strings.Contains(def, "'"+kind+"'") }
	tables := []string{"saved_accounts", "device_winutil_items", "packet_captures", "package_index", "office_deployments", "office_payloads", "auto_install_state"}
	exists := func(table string) bool {
		var ok bool
		if err := super.QueryRow(ctx, `SELECT to_regclass('public.'||$1) IS NOT NULL`, table).Scan(&ok); err != nil {
			t.Fatal(err)
		}
		return ok
	}

	check := func(label string, winutil, capture bool) {
		t.Helper()
		kinds, native := constraint("jobs_kind_check"), constraint("jobs_native_kind")
		for _, k := range []string{"script", "software", "hardening", "winmod", "registry_query", "registry_change", "eventlog_query", "eventlog_manage",
			"maintenance", "linux_firewall", "disk_selftest", "agent_restart", "linux_ssh", "windows_firewall", "windows_change", "software_search"} {
			if !has(kinds, k) {
				t.Errorf("%s: jobs_kind_check lacks %q", label, k)
			}
		}
		if has(kinds, "winutil") != winutil || has(native, "winutil") != winutil {
			t.Errorf("%s: winutil in the lists is not %v", label, winutil)
		}
		if has(kinds, "packet_capture") != capture || has(native, "packet_capture") != capture {
			t.Errorf("%s: packet_capture in the lists is not %v", label, capture)
		}
	}
	check("fresh", true, true)
	for _, table := range tables {
		if !exists(table) {
			t.Errorf("fresh: table %s is missing", table)
		}
	}

	if _, err := provider.DownTo(ctx, 209); err != nil {
		t.Fatalf("down to 209: %v", err)
	}
	check("down", false, false)
	for _, table := range tables {
		if exists(table) {
			t.Errorf("down: table %s is still there", table)
		}
	}
	if _, err := provider.Up(ctx); err != nil {
		t.Fatalf("up again: %v", err)
	}
	check("up again", true, true)
	for _, table := range tables {
		if !exists(table) {
			t.Errorf("up again: table %s is missing", table)
		}
	}
}

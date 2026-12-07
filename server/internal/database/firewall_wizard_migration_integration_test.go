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

// The migrations of release 1.0.0-rc.26 (00201 and 00202: the job kinds and the Linux SSH module name, the files of a script run). The database is checked as a fresh one (all migrations applied) and as one at 00200 that is brought up.
func TestFirewallWizardMigrations(t *testing.T) {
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
		if err := super.QueryRow(ctx, `SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = $1`, name).Scan(&def); err != nil {
			t.Fatalf("constraint %s: %v", name, err)
		}
		return def
	}
	count := func(sql string) int {
		var n int
		if err := super.QueryRow(ctx, sql).Scan(&n); err != nil {
			t.Fatalf("%s: %v", sql, err)
		}
		return n
	}
	kinds := []string{"linux_ssh", "windows_firewall", "windows_change"}
	want := func(when string, present bool) {
		t.Helper()
		for _, k := range kinds {
			for _, c := range []string{"jobs_kind_check", "jobs_native_kind"} {
				if has := strings.Contains(constraint(c), "'"+k+"'"); has != present {
					t.Errorf("%s: %s has %s: %v, want %v", when, c, k, has, present)
				}
			}
		}
		// the kinds that were there stay
		for _, k := range []string{"linux_firewall", "disk_selftest", "agent_restart", "winmod"} {
			if !strings.Contains(constraint("jobs_kind_check"), "'"+k+"'") {
				t.Errorf("%s: jobs_kind_check lost %s", when, k)
			}
		}
		for _, c := range []string{"windows_module_settings_module_check", "windows_module_snapshots_module_check", "alert_policies_module_check"} {
			if has := strings.Contains(constraint(c), "'linux_ssh'"); has != present {
				t.Errorf("%s: %s has linux_ssh: %v, want %v", when, c, has, present)
			}
			if !strings.Contains(constraint(c), "'hyperv'") {
				t.Errorf("%s: %s lost hyperv", when, c)
			}
		}
		tables := count(`SELECT count(*) FROM information_schema.tables WHERE table_name IN ('job_run_files', 'job_run_file_chunks')`)
		if present && tables != 2 {
			t.Errorf("%s: %d run-file tables, want 2", when, tables)
		}
		if !present && tables != 0 {
			t.Errorf("%s: %d run-file tables after down", when, tables)
		}
	}

	want("fresh database", true)
	if _, err := provider.DownTo(ctx, 200); err != nil {
		t.Fatalf("down to 00200: %v", err)
	}
	want("at 00200", false)
	if _, err := provider.UpTo(ctx, 202); err != nil {
		t.Fatalf("up from 00200: %v", err)
	}
	want("from 00200 up", true)
}

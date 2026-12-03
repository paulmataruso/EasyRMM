//go:build integration

package app

import (
	"context"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/config"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/scriptlib"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// The package's tests start the server with a library of two scripts. The
// one EasyRMM ships with changes with every script added to it, and no test
// here is about what it holds.
func init() {
	builtinScripts = func() []scriptlib.Script { return testLibrary }
}

var testLibrary = []scriptlib.Script{
	{
		Entry:       scriptlib.Entry{Key: "linux.disk.space-check", Name: "Disk space check", Category: "Disk and storage", Shell: "bash", TimeoutSeconds: 120},
		Platform:    scriptlib.Linux,
		Description: "Lists the size and free space of every mounted file system.\n\nIt takes no arguments.",
		Body:        "df -h\n",
	},
	{
		Entry:       scriptlib.Entry{Key: "win.disk.space-check", Name: "Disk space check", Category: "Disk and storage", Shell: "powershell", TimeoutSeconds: 120},
		Platform:    scriptlib.Windows,
		Description: "Lists the size and free space of every fixed disk volume.\n\nIt takes no arguments.",
		Body:        "Get-Volume\n",
	},
}

// TestRunWritesTheBuiltinScripts starts the server three times on one
// database (ADR-0094): the first start writes the library to the scripts
// table and records it, the second finds nothing to do, and a start with a
// library the table cannot take fails before anything is served, leaving
// the table as it was.
func TestRunWritesTheBuiltinScripts(t *testing.T) {
	inst := testdb.New(t)
	str := func(sql string) string {
		t.Helper()
		var s string
		if err := inst.DB.ReadTx(context.Background(), database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(context.Background(), sql).Scan(&s)
		}); err != nil {
			t.Fatal(err)
		}
		return s
	}
	const rows = `SELECT coalesce(string_agg(builtin_key || '|' || name || '|' || shell || '|' || category, ',' ORDER BY builtin_key), '') FROM scripts`
	const audits = `SELECT count(*)::text FROM audit_log WHERE action = 'script.builtin_sync'`
	start := func(cfg *config.Config) {
		t.Helper()
		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan error, 1)
		go func() { done <- Run(ctx, cfg, discard()) }()
		resp, _ := get(t, &http.Client{}, "http://"+cfg.ListenOffload+"/api/v1/health", "rmm.test")
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("health: %d", resp.StatusCode)
		}
		// The server answers only after the library is written.
		if got := str(rows); got != "linux.disk.space-check|Disk space check|bash|Disk and storage,win.disk.space-check|Disk space check|powershell|Disk and storage" {
			t.Errorf("built-in scripts of a running server: %s", got)
		}
		cancel()
		select {
		case err := <-done:
			if err != nil {
				t.Fatalf("Run: %v", err)
			}
		case <-time.After(60 * time.Second):
			t.Fatal("Run did not stop")
		}
	}

	if got := str(rows); got != "" {
		t.Fatalf("scripts before the first start: %s", got)
	}
	start(runConfig(t, inst))
	if got := str(audits); got != "1" {
		t.Errorf("audit records of the first start: %s", got)
	}
	before := str(`SELECT string_agg(id::text || updated_at::text, ',' ORDER BY id) FROM scripts`)
	start(runConfig(t, inst))
	if got := str(audits); got != "1" {
		t.Errorf("audit records after a second start: %s", got)
	}
	if got := str(`SELECT string_agg(id::text || updated_at::text, ',' ORDER BY id) FROM scripts`); got != before {
		t.Error("a second start touched the built-in scripts")
	}

	// A library the table cannot take: the server does not start.
	library := builtinScripts
	t.Cleanup(func() { builtinScripts = library })
	builtinScripts = func() []scriptlib.Script {
		bad := testLibrary[1]
		bad.Shell = "zsh"
		return []scriptlib.Script{testLibrary[0], bad}
	}
	cfg := runConfig(t, inst)
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	err := Run(ctx, cfg, discard())
	if err == nil || !strings.Contains(err.Error(), `the built-in script "win.disk.space-check" cannot be stored`) {
		t.Fatalf("a start with a library the table cannot take: %v", err)
	}
	if ctx.Err() != nil {
		t.Error("the server ran until it was stopped instead of failing its start")
	}
	if got := str(`SELECT string_agg(id::text || updated_at::text, ',' ORDER BY id) FROM scripts`); got != before {
		t.Error("a failed start changed the built-in scripts")
	}
}

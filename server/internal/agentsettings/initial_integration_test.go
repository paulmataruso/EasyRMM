//go:build integration

package agentsettings_test

import (
	"context"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/agentsettings"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

func TestLogsInitialIsAppliedOnceAndThenTheConsoleOwnsIt(t *testing.T) {
	w := newWorld(t)
	ctx := context.Background()
	wrote, err := w.svc.ApplyLogsInitial(ctx, agentsettings.LogsInitial{Collect: true})
	if err != nil || !wrote {
		t.Fatalf("first apply: %v %v", wrote, err)
	}
	read := func(key string) string {
		var v string
		err := w.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `SELECT value::text FROM agent_settings WHERE scope = 'platform' AND key = $1`, key).Scan(&v)
		})
		if err != nil {
			t.Fatal(err)
		}
		return v
	}
	if read(agentsettings.LogsCollectKey) != "1" || read(agentsettings.LogsConfigureKey) != "0" {
		t.Error("the switches are not as chosen")
	}
	// A restart with another value changes nothing: the console owns them.
	wrote, err = w.svc.ApplyLogsInitial(ctx, agentsettings.LogsInitial{Configure: true})
	if err != nil || wrote || read(agentsettings.LogsConfigureKey) != "0" {
		t.Errorf("second apply wrote: %v %v", wrote, err)
	}
	var n int
	if err := w.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM audit_log WHERE action = $1 AND details->>'source' = 'EASYRMM_LOGS_INITIAL'`, agentsettings.ActionSet).Scan(&n)
	}); err != nil || n != 2 {
		t.Errorf("audit rows: %d %v", n, err)
	}
}

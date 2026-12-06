//go:build integration

package jobs

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// StoreJobInput raises the system scope for its own statements only: a person's scope still filters every other query of
// the job's transaction, and the scope is back as it was when the call returns, with or without an error.
func TestStoreJobInputRaisesTheScopeOnlyForItsOwnStatements(t *testing.T) {
	f := fwFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	act := winmodTestAction("defender.scope_inputs", func(a *winmod.Action) {
		a.Inputs = []string{"ca.zip"}
		a.Permission, a.Freshness = rbac.PermDefenderView, time.Hour
	})
	f.setCatalog(act)
	dev := f.winmodDevice("HQ-LNX", "linux")
	if _, err := f.svc.Poll(f.ctx, dev, []string{agentproto.CapJobPwsh, agentproto.CapJobParams, agentproto.CapJobInputs}); err != nil {
		t.Fatal(err)
	}
	run, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: dev, Action: act.Name, Params: json.RawMessage(`{"name":"x"}`)})
	if err != nil {
		t.Fatal(err)
	}
	scopeAll := func(tx pgx.Tx) string {
		t.Helper()
		var s string
		if err := tx.QueryRow(f.ctx, `SELECT coalesce(current_setting('easyrmm.scope_all', true), '')`).Scan(&s); err != nil {
			t.Fatal(err)
		}
		return s
	}
	foreign := func(tx pgx.Tx) int {
		t.Helper()
		var n int
		if err := tx.QueryRow(f.ctx, `SELECT count(*) FROM sites WHERE organization_id = $1`, f.globex).Scan(&n); err != nil {
			t.Fatal(err)
		}
		return n
	}
	owner := JobInputOwner{Job: run.JobID, Organization: f.acme, Site: f.hq, Device: dev}
	err = f.db.InTx(f.ctx, admin.Scope, func(tx pgx.Tx) error {
		before := scopeAll(tx)
		if foreign(tx) != 0 {
			t.Fatal("the other organization's rows are visible to this caller")
		}
		if _, err := f.svc.StoreJobInput(f.ctx, tx, owner, "ca.zip", bytes.NewReader([]byte("data"))); err != nil {
			return err
		}
		if got := scopeAll(tx); got != before {
			t.Errorf("scope after a stored input: %q, was %q", got, before)
		}
		if foreign(tx) != 0 {
			t.Error("the other organization's rows are visible after the store")
		}
		// A statement that fails (a device that does not exist) puts the scope back too.
		bad := JobInputOwner{Job: owner.Job, Organization: f.acme, Site: f.hq, Device: uuid.New()}
		if _, err := f.svc.StoreJobInput(f.ctx, tx, bad, "other.zip", strings.NewReader("data")); err == nil {
			t.Error("an input for a device that does not exist must fail")
		}
		if got := scopeAll(tx); got != before {
			t.Errorf("scope after a failed store: %q, was %q", got, before)
		}
		if foreign(tx) != 0 {
			t.Error("the other organization's rows are visible after the failed store")
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
}

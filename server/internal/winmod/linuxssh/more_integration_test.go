//go:build integration

package linuxssh

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// The host's word on a change settles its record: armed stays armed with the host's deadline, a refusal closes it, a
// failed self-check reads as reverted, and a control job's record is read from its output.
func TestChangeSettling(t *testing.T) {
	f := newFx(t)
	dev := f.device(f.hq, "web1")
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.step.ok = true
	status := func(op string) string {
		return f.statusOf(op)
	}
	open := func(params string) string {
		op := uuid.NewString()
		body := `{"opId":"` + op + `","computer":"web1",` + params + `}`
		if err := f.hook(f.event(t, ActConfigPreview, dev, `{"opId":"`+op+`",`+params+`,"action":"config_preview"}`, Preview{Allowed: true})); err != nil {
			t.Fatal(err)
		}
		if _, err := f.jobs.RunWinmod(f.ctx, admin, jobs.WinmodInput{DeviceID: dev, Action: Name(ActConfigApply), Params: json.RawMessage(body),
			Confirm: Name(ActConfigApply) + ":web1"}); err != nil {
			t.Fatal(err)
		}
		return op
	}
	op := open(`"maxAuthTries":4`)
	armed := f.event(t, ActConfigApply, dev, `{"opId":"`+op+`","maxAuthTries":4}`, Applied{Change: ChangeState{OpID: op, State: "armed", Deadline: "2030-01-01T00:00:00Z"}})
	if err := f.hook(armed); err != nil || status(op) != "armed" {
		t.Fatalf("armed: %v %s", err, status(op))
	}
	// A control job's output keeps it, then reverts it.
	rec := func(state string) error {
		line, _ := json.Marshal(map[string]any{"ok": true, "version": 1, "data": ChangeRecord{OpID: op, State: state}})
		return f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
			return f.svc.recordControl(f.ctx, tx, jobs.NativeResult{Payload: json.RawMessage(`{"action":"change_keep","opId":"` + op + `"}`),
				Stdout: winmod.ResultPrefix + string(line)})
		})
	}
	if err := rec("kept"); err != nil || status(op) != "kept" {
		t.Fatalf("kept: %v %s", err, status(op))
	}
	if err := rec("nonsense"); err == nil {
		t.Error("an unknown state was accepted")
	}
	// A refused apply and a failed self-check.
	op2 := open(`"maxAuthTries":5`)
	refused := f.event(t, ActConfigApply, dev, `{"opId":"`+op2+`","maxAuthTries":5}`, nil)
	refused.Result.OK = false
	refused.Result.Error = &winmod.ResultError{Code: "revert_unavailable"}
	if err := f.hook(refused); err != nil || status(op2) != "refused" {
		t.Fatalf("refused: %v %s", err, status(op2))
	}
	op3 := open(`"maxAuthTries":6`)
	probe := f.event(t, ActConfigApply, dev, `{"opId":"`+op3+`","maxAuthTries":6}`, nil)
	probe.Result.OK = false
	probe.Result.Error = &winmod.ResultError{Code: "probe_failed"}
	if err := f.hook(probe); err != nil || status(op3) != "reverted" {
		t.Fatalf("probe_failed: %v %s", err, status(op3))
	}
	bad := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return f.svc.recordControl(f.ctx, tx, jobs.NativeResult{Payload: json.RawMessage(`{}`), Stdout: "garbage"})
	})
	if bad == nil {
		t.Error("garbage was recorded")
	}
	_ = changes.HostKept
}

func (f *fx) statusOf(op string) string {
	var s string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT status FROM device_changes WHERE id = $1`, uuid.MustParse(op)).Scan(&s)
	}); err != nil {
		f.t.Fatal(err)
	}
	return s
}

// ListBackups: a computer's own keys, the organization's others only where the caller may harden, nothing private.
func TestListBackups(t *testing.T) {
	f := newFx(t)
	a := f.device(f.hq, "web1")
	b := f.device(f.annex, "web2")
	for _, d := range []uuid.UUID{a, b} {
		if err := f.hook(f.event(t, ActHostKeyBackup, d, `{}`, Sealed{Sealed: []SealedKey{f.sealed(t, "/etc/ssh/ssh_host_ed25519_key")}})); err != nil {
			t.Fatal(err)
		}
	}
	orgAdmin := f.user("org@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	hq := f.user("hq@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	own, err := f.svc.ListBackups(f.ctx, orgAdmin, a, false)
	if err != nil || len(own) != 1 || own[0].DeviceName != "web1" || own[0].CredentialID == nil {
		t.Fatalf("own: %v %v", own, err)
	}
	others, err := f.svc.ListBackups(f.ctx, orgAdmin, a, true)
	if err != nil || len(others) != 1 || others[0].DeviceName != "web2" {
		t.Fatalf("organization: %v %v", others, err)
	}
	if hqOthers, err := f.svc.ListBackups(f.ctx, hq, a, true); err != nil || len(hqOthers) != 0 {
		t.Fatalf("a site administrator saw another site's keys: %v %v", hqOthers, err)
	}
	if _, err := f.svc.ListBackups(f.ctx, tech, a, false); err == nil {
		t.Error("a technician listed the backups")
	}
	raw, _ := json.Marshal(own)
	if s := string(raw); strings.Contains(s, "PRIVATE") || strings.Contains(s, "\"ct\"") || strings.Contains(s, "\"enc\"") {
		t.Errorf("private material in the list: %s", s)
	}
	// Restoring writes the row for the target computer.
	if err := f.hook(f.event(t, ActHostKeyRestore, b, `{"keyId":"`+own[0].ID.String()+`"}`, Restored{Path: "/etc/ssh/ssh_host_ed25519_key", Fingerprint: own[0].Fingerprint})); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM ssh_keys WHERE device_id = $1 AND origin = 'restored'`, b); n != 1 {
		t.Fatalf("restored rows: %d", n)
	}
	if _, _, err := (credentialKeys{f.ks}).CredentialKey(f.ctx, f.acme); err != nil {
		t.Fatal(err)
	}
}

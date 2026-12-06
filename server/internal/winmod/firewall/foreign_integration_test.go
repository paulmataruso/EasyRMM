//go:build integration

package firewall

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

type foreignEnv struct {
	t      *testing.T
	ctx    context.Context
	db     *database.DB
	cs     *changes.Service
	js     *jobs.Service
	device uuid.UUID
}

func newForeignEnv(t *testing.T) *foreignEnv {
	t.Helper()
	inst := testdb.New(t)
	e := &foreignEnv{t: t, ctx: context.Background(), db: inst.DB}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	logger := audit.New(inst.DB, time.Now)
	e.js = jobs.New(inst.DB, logger, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	e.cs = changes.New(inst.DB, e.js, logger, log)
	RegisterChanges(e.cs, e.js)
	var org, site uuid.UUID
	e.do(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`, &org)
	e.do(`INSERT INTO sites (organization_id, name) VALUES ('`+org.String()+`', 'HQ') RETURNING id`, &site)
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	if err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
			VALUES ($1, $2, 'W11', 'W11', 'windows', $3, now(), now()) RETURNING id`, org, site, key).Scan(&e.device)
	}); err != nil {
		t.Fatal(err)
	}
	return e
}

func (e *foreignEnv) do(sql string, dest *uuid.UUID) {
	e.t.Helper()
	if err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(e.ctx, sql).Scan(dest) }); err != nil {
		e.t.Fatal(err)
	}
}

// open arms a round-trip change the way the winmod job does, in the transaction that creates the job.
func (e *foreignEnv) open() uuid.UUID {
	e.t.Helper()
	id := uuid.New()
	err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return e.cs.Open(e.ctx, tx, access.System("test"), e.device, jobs.ChangeRef{OpID: id, Module: ChangeModule, RoundTrip: true, SpecSha: "x"})
	})
	if err != nil {
		e.t.Fatal(err)
	}
	return id
}

func (e *foreignEnv) status(id uuid.UUID) (status string, keepDue bool) {
	e.t.Helper()
	if err := e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT status, keep_due FROM device_changes WHERE id = $1`, id).Scan(&status, &keepDue)
	}); err != nil {
		e.t.Fatal(err)
	}
	return
}

func (e *foreignEnv) result(action string, id uuid.UUID, res *winmod.Result) {
	e.t.Helper()
	params, _ := json.Marshal(map[string]string{"opId": id.String()})
	err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return RecordForeign(e.cs)(e.ctx, tx, jobs.WinmodResultEvent{Action: winmod.Action{Name: action}, DeviceID: e.device, Result: res, Params: params})
	})
	if err != nil {
		e.t.Fatal(err)
	}
}

func TestForeignResultsSettleTheChange(t *testing.T) {
	e := newForeignEnv(t)
	armed := &winmod.Result{OK: true, Data: json.RawMessage(`{"summary":"x","name":"n","ruleId":"r","change":{"opId":"o","state":"armed","deadlineUtc":"2026-12-06T10:00:00.000Z","windowSeconds":180}}`)}

	id := e.open()
	e.result(ActionForeignUpdate, id, armed)
	if s, due := e.status(id); s != "armed" || !due {
		t.Errorf("armed result: %s keep_due=%v (a round trip is kept by the server once the host reports it)", s, due)
	}

	// The host turned it down before arming: nothing changed, the computer is free again.
	e.exec(`UPDATE device_changes SET status = 'reverted' WHERE id = $1`, id)
	id = e.open()
	e.result(ActionForeignDelete, id, &winmod.Result{Error: &winmod.ResultError{Code: "rule_not_restorable", Message: "no"}})
	if s, _ := e.status(id); s != "refused" {
		t.Errorf("a refusal settled as %s", s)
	}

	// Failed after arming: the host is putting it back.
	id = e.open()
	e.result(ActionForeignEnable, id, &winmod.Result{Error: &winmod.ResultError{Code: "change_failed", Message: "no"}})
	if s, _ := e.status(id); s != "reverting" {
		t.Errorf("a failure after arming settled as %s", s)
	}
	e.exec(`UPDATE device_changes SET status = 'reverted' WHERE id = $1`, id)

	// A failure the script could not classify leaves the change armed for the server's own read at the deadline.
	id = e.open()
	e.result(ActionForeignEnable, id, &winmod.Result{Error: &winmod.ResultError{Code: "command_failed", Message: "no"}})
	if s, _ := e.status(id); s != "armed" {
		t.Errorf("command_failed settled as %s", s)
	}
	// Another action's result and an unknown change are ignored.
	e.result("windows_firewall.rule_update", id, armed)
	e.result(ActionForeignUpdate, uuid.New(), armed)
}

func (e *foreignEnv) exec(sql string, args ...any) {
	e.t.Helper()
	if err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(e.ctx, sql, args...); return err }); err != nil {
		e.t.Fatal(err)
	}
}

func TestControlResultsSettleTheChange(t *testing.T) {
	e := newForeignEnv(t)
	record := RecordControl(e.cs)
	run := func(id uuid.UUID, data string) error {
		payload, _ := json.Marshal(map[string]string{"opId": id.String()})
		return e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error {
			return record(e.ctx, tx, jobs.NativeResult{Device: e.device, Payload: payload, Stdout: winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data + `,"error":null}`})
		})
	}
	id := e.open()
	if err := run(id, `{"verb":"keep","opId":"x","code":"kept","state":"kept"}`); err != nil {
		t.Fatal(err)
	}
	if s, _ := e.status(id); s != "kept" {
		t.Errorf("keep settled as %s", s)
	}
	// The host put it back first: a late keep says so, and nothing reopens.
	id = e.open()
	if err := run(id, `{"verb":"keep","opId":"x","code":"already_reverted","state":"reverted"}`); err != nil {
		t.Fatal(err)
	}
	if s, _ := e.status(id); s != "reverted" {
		t.Errorf("a late keep settled as %s", s)
	}
	// A computer that cannot be read is a refused result, not a settled one.
	bad := jobs.NativeResult{Device: e.device, Payload: json.RawMessage(`{"opId":"` + id.String() + `"}`), Stdout: "nothing"}
	err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error { return record(e.ctx, tx, bad) })
	var refused jobs.RefusedResult
	if err == nil || !errors.As(err, &refused) {
		t.Errorf("an unreadable answer: %v", err)
	}
}

// A plain write, and a foreign one, are refused while a change is open (the gate names the open change).
func TestWritesAreRefusedWhileAChangeIsOpen(t *testing.T) {
	e := newForeignEnv(t)
	e.open()
	for _, a := range append(append([]string{}, WriteActions...), ActionForeignUpdate) {
		err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error { return e.cs.Gate(e.ctx, tx, e.device, jobs.KindWinmod, a) })
		if err == nil {
			t.Errorf("%s passed the gate while a change is open", a)
		}
	}
	err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return e.cs.Gate(e.ctx, tx, e.device, jobs.KindWinmod, "windows_firewall.rules")
	})
	if err != nil {
		t.Errorf("a read was refused: %v", err)
	}
}

// A keep keeps what the host's record says of the change (its kind and what it saved), since the computer drops the record soon after:
// the wizard's undo is built from it. A kept undo marks the policy it took away as undone.
func TestKeptChangeKeepsItsSavedStateAndAKeptUndoMarksThePolicyUndone(t *testing.T) {
	e := newForeignEnv(t)
	record := RecordControl(e.cs)
	run := func(id uuid.UUID, data string) {
		t.Helper()
		payload, _ := json.Marshal(map[string]string{"opId": id.String()})
		err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error {
			return record(e.ctx, tx, jobs.NativeResult{Device: e.device, Payload: payload, Stdout: winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data + `,"error":null}`})
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	policy := e.open()
	run(policy, `{"verb":"keep","opId":"x","code":"kept","state":"kept","kind":"apply","saved":{"kind":"apply","created":["EasyRMM-P-1-01"]}}`)
	var hs struct {
		Kind  string `json:"kind"`
		Saved struct {
			Created []string `json:"created"`
		} `json:"saved"`
	}
	if err := e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		var raw []byte
		if err := tx.QueryRow(e.ctx, `SELECT host_state FROM device_changes WHERE id = $1`, policy).Scan(&raw); err != nil {
			return err
		}
		return json.Unmarshal(raw, &hs)
	}); err != nil {
		t.Fatal(err)
	}
	if hs.Kind != "apply" || len(hs.Saved.Created) != 1 {
		t.Errorf("the kept change's record lost what the host saved: %+v", hs)
	}

	undo := e.open()
	run(undo, `{"verb":"keep","opId":"x","code":"kept","state":"kept","kind":"undo","saved":{"kind":"undo","undoes":"`+policy.String()+`"}}`)
	if s, _ := e.status(policy); s != "undone" {
		t.Errorf("the policy a kept undo took away is %s, want undone", s)
	}
	if s, _ := e.status(undo); s != "kept" {
		t.Errorf("the undo itself is %s", s)
	}
}

// The server names the changes it has settled, for the computer to drop its records of them: only closed ones, not a failed revert, not an
// open one, and not one closed a moment ago.
func TestSettledIDsNameOnlyWhatTheComputerMayDrop(t *testing.T) {
	e := newForeignEnv(t)
	mk := func(status, closed string) uuid.UUID {
		id := e.open()
		e.exec(`UPDATE device_changes SET status = $2, closed_at = `+closed+` WHERE id = $1`, id, status)
		return id
	}
	// One open change at a time per computer: each is closed before the next is opened.
	kept := mk("kept", "now() - interval '1 hour'")
	reverted := mk("reverted", "now() - interval '2 hours'")
	undone := mk("undone", "now() - interval '3 hours'")
	refused := mk("refused", "now() - interval '4 hours'")
	_ = mk("revert_failed", "now() - interval '5 hours'")
	_ = mk("kept", "now() - interval '1 minute'")
	open := e.open()
	var got []string
	if err := e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		var err error
		got, err = changes.SettledIDs(e.ctx, tx, e.device, time.Now())
		return err
	}); err != nil {
		t.Fatal(err)
	}
	want := []string{kept.String(), reverted.String(), undone.String(), refused.String()}
	if len(got) != len(want) {
		t.Fatalf("named %v, want %v (not the open %s)", got, want, open)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("named %v, want %v", got, want)
		}
	}
	// The foreign actions ask for the same list when the job is made.
	var inj *winmod.Prepared
	if err := e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		var err error
		inj, err = prepareForeign(e.ctx, tx, winmod.PrepareRequest{Device: winmod.OperationDevice{ID: e.device}})
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if ids, _ := inj.Inject["_clean"].([]string); len(ids) != len(want) {
		t.Errorf("prepareForeign injects %v", inj.Inject)
	}
}

//go:build integration

package switchchange

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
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
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/network"
)

type extEnv struct {
	t      *testing.T
	ctx    context.Context
	db     *database.DB
	cs     *changes.Service
	device uuid.UUID
}

func newExtEnv(t *testing.T) *extEnv {
	t.Helper()
	inst := testdb.New(t)
	e := &extEnv{t: t, ctx: context.Background(), db: inst.DB}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	logger := audit.New(inst.DB, time.Now)
	js := jobs.New(inst.DB, logger, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	e.cs = changes.New(inst.DB, js, logger, log)
	RegisterChanges(e.cs, js)
	var org, site uuid.UUID
	e.scan(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`, &org)
	e.scan(`INSERT INTO sites (organization_id, name) VALUES ('`+org.String()+`', 'HQ') RETURNING id`, &site)
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	if err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
			VALUES ($1, $2, 'HV1', 'HV1', 'windows', $3, now(), now()) RETURNING id`, org, site, key).Scan(&e.device)
	}); err != nil {
		t.Fatal(err)
	}
	return e
}

func (e *extEnv) scan(sql string, dest *uuid.UUID) {
	e.t.Helper()
	if err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(e.ctx, sql).Scan(dest) }); err != nil {
		e.t.Fatal(err)
	}
}

// open records a change the way the winmod job does for an external action: armed, kept by a person (no round trip), window of 180 seconds.
func (e *extEnv) open() uuid.UUID {
	e.t.Helper()
	id := uuid.New()
	err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return e.cs.Open(e.ctx, tx, access.System("test"), e.device, jobs.ChangeRef{OpID: id, Module: network.ChangeModule, WindowSeconds: 180, SpecSha: "x"})
	})
	if err != nil {
		e.t.Fatal(err)
	}
	return id
}

func (e *extEnv) row(id uuid.UUID) (status string, already bool, kind string) {
	e.t.Helper()
	if err := e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT status, already_reverted, kind FROM device_changes WHERE id = $1`, id).Scan(&status, &already, &kind)
	}); err != nil {
		e.t.Fatal(err)
	}
	return
}

func (e *extEnv) result(action string, id uuid.UUID, res *winmod.Result) {
	e.t.Helper()
	params, _ := json.Marshal(map[string]string{"opId": id.String()})
	err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return RecordExternal(e.cs)(e.ctx, tx, jobs.WinmodResultEvent{Action: winmod.Action{Name: action}, DeviceID: e.device, Result: res, Params: params})
	})
	if err != nil {
		e.t.Fatal(err)
	}
}

func (e *extEnv) settle(id uuid.UUID, rec changes.HostRecord) {
	e.t.Helper()
	if err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error { return e.cs.Settle(e.ctx, tx, id, rec) }); err != nil {
		e.t.Fatal(err)
	}
}

func (e *extEnv) gate(action string) error {
	return e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error { return e.cs.Gate(e.ctx, tx, e.device, jobs.KindWinmod, action) })
}

func armedResult(deadline time.Time) *winmod.Result {
	d, _ := json.Marshal(network.ExternalChanged{Done: true, Change: network.ExternalChange{OpID: "o", State: "armed", DeadlineUTC: deadline.UTC().Format("2006-01-02T15:04:05.000Z"), WindowSeconds: 180}})
	return &winmod.Result{OK: true, Data: d}
}

// The registration (RegisterChanges): while an external change is open, every switch and adapter write, and the three external actions,
// are refused with revert_pending (the open change is the block; there is no other hold), and a read passes. With nothing open they pass.
func TestAnOpenChangeBlocksEverySwitchWrite(t *testing.T) {
	e := newExtEnv(t)
	for _, a := range network.WriteActions() {
		if err := e.gate(a); err != nil {
			t.Errorf("%s was refused with nothing open: %v", a, err)
		}
	}
	id := e.open()
	for _, a := range network.WriteActions() {
		if err := e.gate(a); err == nil {
			t.Errorf("%s passed the gate while a switch change is open", a)
		}
	}
	if err := e.gate("hyperv.switch_list"); err != nil {
		t.Errorf("a read was refused: %v", err)
	}
	// A second change cannot be opened at all (one open change per computer).
	err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return e.cs.Open(e.ctx, tx, access.System("test"), e.device, jobs.ChangeRef{OpID: uuid.New(), Module: network.ChangeModule, WindowSeconds: 180, SpecSha: "y"})
	})
	if err == nil {
		t.Error("a second change was opened")
	}
	e.settle(id, changes.HostRecord{State: changes.HostReverted})
	if err := e.gate(network.ActionExternalCreate); err != nil {
		t.Errorf("a reverted change still blocks: %v", err)
	}
}

// A result settles only what the host said, and never as kept or reverted. The window of 180 seconds is the one the server recorded.
func TestExternalResultsSettleTheChange(t *testing.T) {
	e := newExtEnv(t)

	id := e.open()
	if s, _, k := e.row(id); s != "armed" || k != "manual" {
		t.Fatalf("an opened change is %s (%s), a person keeps it", s, k)
	}
	e.result(network.ActionExternalCreate, id, armedResult(time.Now().Add(3*time.Minute)))
	if s, _, _ := e.row(id); s != "armed" {
		t.Errorf("an armed result settled as %s", s)
	}
	var deadline *time.Time
	if err := e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT host_deadline FROM device_changes WHERE id = $1`, id).Scan(&deadline)
	}); err != nil || deadline == nil {
		t.Errorf("the host's deadline was not kept: %v", err)
	}

	// The host turned it down before arming: nothing was changed and the computer is free again.
	e.settle(id, changes.HostRecord{State: changes.HostReverted})
	id = e.open()
	e.result(network.ActionExternalSet, id, &winmod.Result{Error: &winmod.ResultError{Code: "reached_over_nic", Message: "no"}})
	if s, _, _ := e.row(id); s != "refused" {
		t.Errorf("a refusal settled as %s", s)
	}

	// Failed after arming: the host is putting it back at once.
	id = e.open()
	e.result(network.ActionExternalRemove, id, &winmod.Result{Error: &winmod.ResultError{Code: "change_failed", Message: "no"}})
	if s, _, _ := e.row(id); s != "reverting" {
		t.Errorf("a failure after arming settled as %s", s)
	}
	e.settle(id, changes.HostRecord{State: changes.HostReverted})

	// A failure the script could not classify leaves the change armed for the server's own read at the deadline.
	id = e.open()
	e.result(network.ActionExternalCreate, id, &winmod.Result{Error: &winmod.ResultError{Code: "command_failed", Message: "no"}})
	if s, _, _ := e.row(id); s != "armed" {
		t.Errorf("command_failed settled as %s", s)
	}
	// Another action's result and an unknown change are ignored.
	e.result("hyperv.switch_set", id, armedResult(time.Now().Add(time.Minute)))
	e.result(network.ActionExternalCreate, uuid.New(), armedResult(time.Now().Add(time.Minute)))
}

// "Reverted, unconfirmed": a stale view never settles a change as committed. A result that arrives after the host's deadline settles nothing;
// one that arrives after the server learned the change was put back cannot bring it back; and a keep that comes too late is told "reverted".
func TestAStaleViewNeverCommits(t *testing.T) {
	e := newExtEnv(t)

	// The apply result arrives after the deadline: the change stays as it is (armed, awaiting the server's own read of the host), never kept.
	id := e.open()
	e.result(network.ActionExternalSet, id, armedResult(time.Now().Add(-time.Minute)))
	if s, _, _ := e.row(id); s != "armed" {
		t.Errorf("a late result changed the status to %s", s)
	}
	// The server's read says the host put it back; a late "armed" cannot undo that.
	e.settle(id, changes.HostRecord{State: changes.HostReverted})
	e.result(network.ActionExternalSet, id, armedResult(time.Now().Add(time.Hour)))
	if s, _, _ := e.row(id); s != "reverted" {
		t.Errorf("a late armed result brought a reverted change back: %s", s)
	}
	// A keep that arrives when the host has already reverted is told so, and nothing is kept.
	id = e.open()
	e.settle(id, changes.HostRecord{State: changes.HostAlreadyReverted})
	if s, already, _ := e.row(id); s != "reverted" || !already {
		t.Errorf("a late keep settled as %s (already reverted %v)", s, already)
	}
	e.settle(id, changes.HostRecord{State: changes.HostKept})
	if s, _, _ := e.row(id); s != "reverted" {
		t.Errorf("a keep after the revert settled as %s", s)
	}
	// A change the server never heard back about is closed as unknown, which no longer blocks the computer: the console shows it as
	// "reverted, unconfirmed" and a later word of the host still overrides it.
	id = e.open()
	if err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(e.ctx, `UPDATE device_changes SET status = 'unknown', closed_at = now() WHERE id = $1`, id)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	if err := e.gate(network.ActionExternalCreate); err != nil {
		t.Errorf("an unknown change blocks the computer: %v", err)
	}
	e.settle(id, changes.HostRecord{State: changes.HostReverted})
	if s, _, _ := e.row(id); s != "reverted" {
		t.Errorf("the host's late word did not settle an unknown change: %s", s)
	}
}

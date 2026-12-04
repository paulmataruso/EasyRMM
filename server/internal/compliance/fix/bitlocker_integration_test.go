//go:build integration

package fix_test

import (
	"context"
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/engine"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/fix"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/bitlocker"
)

const bitlockerControl = "win.bitlocker.protected"

// escrowGate stands for the keystore's half of the verified-escrow gate and notes what had been made when it was asked.
type escrowGate struct {
	err   error
	asked int
	jobs  func() int
	// jobsAtAsk is how many jobs existed when the gate was asked: none, since the gate comes first.
	jobsAtAsk int
}

func (g *escrowGate) EnableReady(context.Context, uuid.UUID, uuid.UUID) error {
	g.asked++
	g.jobsAtAsk = g.jobs()
	return g.err
}

type allModules struct{}

func (allModules) Allowed(context.Context, uuid.UUID, uuid.UUID, modules.Module) bool { return true }

// BitLocker's fix is handed to the module's enable action: the typed agreement and step-up of the queue, then the server's
// escrow gate before any job, and never for a computer with no TPM (ADR-0078 and ADR-0081, amended 2026-12-04).
func TestBitLockerFixIsHandedToTheEnableActionEscrowFirst(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.RoleOrgAdmin, f.acme)
	cat, err := winmod.NewCatalog(bitlocker.Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	gate := &escrowGate{jobs: func() int { return f.n(`SELECT count(*) FROM jobs`) }}
	f.jobs.SetWinmod(cat, allModules{}, nil)
	f.jobs.SetEscrowGate(gate)
	f.exec(`UPDATE devices SET agent_accepts = '{job.params}' WHERE id = $1`, f.win)

	f.store(f.win, "bitlocker", "not_in_place", `{"settings":[{"id":"bitlocker-protected","state":"not_in_place","value":"off","want":"on"}]}`)
	if _, err := f.eng.StartScan(f.ctx, admin, f.acme, engine.ScanInput{Profile: "win-server-baseline"}); err != nil {
		t.Fatal(err)
	}
	it := f.item(admin, bitlockerControl)
	if it.Tier != fix.T3 || it.ApplyBlocked != "" || len(it.Guards) != 0 || it.UndoKind != "none" {
		t.Fatalf("the item: tier %s, blocked %q, guards %v, undo %s", it.Tier, it.ApplyBlocked, it.Guards, it.UndoKind)
	}
	apply := fix.ApplyInput{ItemIDs: []uuid.UUID{it.ID}, Agreement: fix.Agreement{Agreed: true, Typed: "HQ-WIN"}}
	untouched := func(why string) {
		t.Helper()
		if f.n(`SELECT count(*) FROM jobs`) != 0 || f.n(`SELECT count(*) FROM compliance_fix_agreements`) != 0 {
			t.Fatalf("%s: a job or an agreement was made", why)
		}
		if got := f.item(admin, bitlockerControl).State; got != fix.StateOpen {
			t.Fatalf("%s: the item is %s", why, got)
		}
	}

	// No TPM reported, then none present: refused before anything is recorded, and the gate is not even asked.
	for name, inv := range map[string]string{"no inventory": "", "no facts": `{}`, "a TPM was not read": `{"security":{}}`, "no TPM": `{"security":{"tpm":{"present":false}}}`} {
		if inv != "" {
			f.exec(`INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64), $2::jsonb)
				ON CONFLICT (device_id) DO UPDATE SET data = EXCLUDED.data`, f.win, inv)
		}
		_, err := f.fix.Apply(f.ctx, admin, f.acme, apply)
		var e *apperr.Error
		if !errors.As(err, &e) || e.Code != "no_tpm" {
			t.Fatalf("%s: %v", name, err)
		}
		untouched(name)
	}
	if gate.asked != 0 {
		t.Fatalf("the escrow gate was asked %d times for a computer with no TPM", gate.asked)
	}

	// A TPM, but the key cannot be escrowed and verified: the gate refuses before a job exists, the item stays open.
	f.exec(`UPDATE device_inventory SET data = '{"security":{"tpm":{"present":true,"version":"2.0"}}}'::jsonb WHERE device_id = $1`, f.win)
	gate.err = apperr.Conflict("escrow_not_ready", "The keystore cannot escrow the key now.")
	if _, err := f.fix.Apply(f.ctx, admin, f.acme, apply); err == nil {
		t.Fatal("applied although the escrow failed")
	}
	if gate.asked != 1 || f.n(`SELECT count(*) FROM jobs`) != 0 {
		t.Fatalf("gate asked %d times, %d jobs", gate.asked, f.n(`SELECT count(*) FROM jobs`))
	}
	if got := f.item(admin, bitlockerControl).State; got != fix.StateOpen {
		t.Fatalf("after a failed escrow the item is %s", got)
	}
	if f.n(`SELECT count(*) FROM audit_log WHERE action = 'compliance.fix.dispatch_failed'`) != 1 {
		t.Error("the refusal was not audited")
	}

	// Escrow ready: the module's enable action is the job, asked after the gate, for the system volume, and the item applies.
	gate.err = nil
	out, err := f.fix.Apply(f.ctx, admin, f.acme, apply)
	if err != nil || len(out) != 1 || out[0].State != fix.StateApplying || out[0].ApplyJobID == nil {
		t.Fatalf("%+v, %#v", out, err)
	}
	if gate.asked != 2 || gate.jobsAtAsk != 0 {
		t.Errorf("the gate was asked %d times, with %d jobs made at that time", gate.asked, gate.jobsAtAsk)
	}
	if got := f.str(`SELECT kind FROM jobs WHERE id = $1`, *out[0].ApplyJobID); got != "winmod" {
		t.Errorf("the job's kind: %q", got)
	}
	if got := f.str(`SELECT winmod->>'action' FROM jobs WHERE id = $1`, *out[0].ApplyJobID); got != "bitlocker.enable" {
		t.Errorf("the job's action: %q", got)
	}
	if f.n(`SELECT count(*) FROM audit_log WHERE action = 'winmod.bitlocker.enable'`) != 1 {
		t.Error("the action's own audit row is missing")
	}
	if f.n(`SELECT count(*) FROM compliance_fix_agreements WHERE item_id = $1 AND typed_text = 'HQ-WIN' AND step_up`, it.ID) < 1 {
		t.Error("the agreement does not hold the typed name and the step-up")
	}
}

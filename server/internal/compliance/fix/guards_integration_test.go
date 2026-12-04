//go:build integration

package fix_test

import (
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/compliance/fix"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A lock-out guard is lifted by a typed agreement, for one item, and the lift is recorded (ADR-0078, "Lock-out guards").
func TestTypedAgreementLiftsAGuardItemByItem(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.RoleOrgAdmin, f.acme)
	f.seed(admin)
	acc, auto := f.item(admin, minLen), f.item(admin, autorun)
	if len(acc.Guards) != 1 || acc.Guards[0].Key != "lockout_exposed" || len(auto.Guards) != 0 || len(acc.LiftedGuards) != 0 {
		t.Fatalf("guards offered: accounts %+v, autoplay %+v", acc.Guards, auto.Guards)
	}
	lift := map[string][]string{acc.ID.String(): {"lockout_exposed"}}
	agree := fix.Agreement{Agreed: true}

	// Not without the name, not for a guard that does not belong to the item, not for an item outside the request.
	if _, err := f.fix.Apply(f.ctx, admin, f.acme, fix.ApplyInput{ItemIDs: []uuid.UUID{acc.ID}, Lifts: lift, Agreement: agree}); err == nil {
		t.Error("a guard was lifted without the computer's name")
	} else {
		field(t, err, "typed")
	}
	if _, err := f.fix.Apply(f.ctx, admin, f.acme, fix.ApplyInput{ItemIDs: []uuid.UUID{auto.ID}, Agreement: fix.Agreement{Agreed: true, Typed: "HQ-WIN"},
		Lifts: map[string][]string{auto.ID.String(): {"lockout_exposed"}}}); err == nil {
		t.Error("a guard of another group of settings was lifted")
	} else {
		field(t, err, "lifts")
	}
	if _, err := f.fix.Apply(f.ctx, admin, f.acme, fix.ApplyInput{ItemIDs: []uuid.UUID{auto.ID}, Agreement: fix.Agreement{Agreed: true, Typed: "HQ-WIN"}, Lifts: lift}); err == nil {
		t.Error("a lift for an item outside the request was accepted")
	}
	if f.n(`SELECT count(*) FROM jobs`) != 0 || f.n(`SELECT count(*) FROM compliance_fix_agreements`) != 0 {
		t.Fatal("a refused lift left a job or an agreement")
	}

	// With the name: the job carries the option, the agreement and the item record the lift.
	out, err := f.fix.Apply(f.ctx, admin, f.acme, fix.ApplyInput{ItemIDs: []uuid.UUID{acc.ID}, Lifts: lift, Agreement: fix.Agreement{Agreed: true, Typed: "hq-win"}})
	if err != nil || out[0].State != fix.StateApplying || len(out[0].LiftedGuards) != 1 {
		t.Fatalf("%+v, %v", out, err)
	}
	if got := f.str(`SELECT hardening->'options'->>'lockoutExposed' FROM jobs ORDER BY created_at DESC LIMIT 1`); got != "true" {
		t.Errorf("the job's options: %q", got)
	}
	if f.n(`SELECT count(*) FROM compliance_fix_agreements WHERE item_id = $1 AND lifted_guards = ARRAY['lockout_exposed']`, acc.ID) != 1 {
		t.Error("the agreement does not record the lifted guard")
	}
	if got := f.str(`SELECT details->'liftedGuards'->>0 FROM audit_log WHERE action = 'compliance.fix.agreed' ORDER BY occurred_at DESC LIMIT 1`); got != "lockout_exposed" {
		t.Errorf("the audit event: %q", got)
	}

	// An item agreed to without a lift carries none.
	out, err = f.fix.Apply(f.ctx, admin, f.acme, fix.ApplyInput{ItemIDs: []uuid.UUID{auto.ID}, Agreement: agree})
	if err != nil || len(out[0].LiftedGuards) != 0 {
		t.Fatalf("%+v, %v", out, err)
	}
}

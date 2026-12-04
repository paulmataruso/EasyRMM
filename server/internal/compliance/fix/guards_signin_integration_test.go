//go:build integration

package fix_test

import (
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/compliance/engine"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/fix"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func guardKeys(it fix.Item) []string {
	out := []string{}
	for _, g := range it.Guards {
		out = append(out, g.Key)
	}
	return out
}

// The sign-in rights and last administrator guards are offered on their own settings only, and are lifted by the typed
// name; the job carries the option and the agreement the lift (ADR-0073 and ADR-0078, amended 2026-12-04).
func TestTypedAgreementLiftsSigninGuards(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.RoleOrgAdmin, f.acme)
	f.store(f.win, "accounts", "not_in_place", `{"settings":[`+
		`{"id":"accounts-deny-network","state":"not_in_place","value":"1 not denied","want":"denied to Guests"},`+
		`{"id":"accounts-admin-disabled","state":"not_in_place","value":"1","want":"0"},`+
		`{"id":"accounts-min-length","state":"not_in_place","value":"8","want":"14"}]}`)
	if _, err := f.eng.StartScan(f.ctx, admin, f.acme, engine.ScanInput{Profile: "win-server-baseline"}); err != nil {
		t.Fatal(err)
	}
	deny, adm, short := f.item(admin, "win.accounts.deny-network"), f.item(admin, "win.accounts.admin-disabled"), f.item(admin, minLen)
	if got := guardKeys(deny); len(got) != 2 || got[1] != "deny_logon" {
		t.Errorf("deny-network guards: %v", got)
	}
	if got := guardKeys(adm); len(got) != 2 || got[1] != "last_admin" {
		t.Errorf("admin-disabled guards: %v", got)
	}
	if got := guardKeys(short); len(got) != 1 || got[0] != "lockout_exposed" {
		t.Errorf("min-length guards: %v", got)
	}
	if deny.Tier != fix.T3 || adm.Tier != fix.T3 {
		t.Errorf("tiers %s and %s: a sign-in change is tier 3", deny.Tier, adm.Tier)
	}

	// Not on a setting the guard does not hold, and not without the computer's name.
	if _, err := f.fix.Apply(f.ctx, admin, f.acme, fix.ApplyInput{ItemIDs: []uuid.UUID{short.ID}, Agreement: fix.Agreement{Agreed: true, Typed: "HQ-WIN"},
		Lifts: map[string][]string{short.ID.String(): {"deny_logon"}}}); err == nil {
		t.Error("deny_logon was lifted on a setting it does not hold")
	} else {
		field(t, err, "lifts")
	}
	lift := map[string][]string{deny.ID.String(): {"deny_logon"}}
	if _, err := f.fix.Apply(f.ctx, admin, f.acme, fix.ApplyInput{ItemIDs: []uuid.UUID{deny.ID}, Lifts: lift, Agreement: fix.Agreement{Agreed: true}}); err == nil {
		t.Error("a sign-in guard was lifted without the computer's name")
	} else {
		field(t, err, "typed")
	}
	if f.n(`SELECT count(*) FROM jobs`) != 0 || f.n(`SELECT count(*) FROM compliance_fix_agreements`) != 0 {
		t.Fatal("a refused lift left a job or an agreement")
	}
}

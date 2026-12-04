//go:build integration

package fix_test

import (
	"context"
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/engine"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/fix"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/grouppolicy"
)

type chosenSource struct{ ids []uuid.UUID }

func (c *chosenSource) Chosen(context.Context, uuid.UUID) ([]uuid.UUID, error) { return c.ids, nil }

// A registry-based domain controller fix goes to EasyRMM's own GPO through the Group Policy module's compliance action, and only on
// the controller chosen for the domain; a security-template setting on a controller is "fix in Group Policy Management" with its
// exact path (ADR-0078, amended 2026-12-04, decided in review).
func TestDomainControllerFixes(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.RoleOrgAdmin, f.acme)
	cat, err := winmod.NewCatalog(grouppolicy.Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	f.jobs.SetWinmod(cat, allModules{}, nil)
	f.exec(`UPDATE devices SET agent_accepts = '{job.params}', roles = '[{"name":"ad_ds"}]'::jsonb WHERE id = $1`, f.win)
	chosen := &chosenSource{}
	f.fix.SetControllers(chosen)

	f.store(f.win, "dc", "not_in_place", `{"settings":[{"id":"dc-kerberos-types","state":"not_in_place","value":"28","want":"24"}]}`)
	f.store(f.win, "accounts", "not_in_place", `{"settings":[{"id":"accounts-min-length","state":"not_in_place","value":"8","want":"14"},{"id":"accounts-deny-network","state":"not_in_place","value":"1 not denied","want":"x"}]}`)
	if _, err := f.eng.StartScan(f.ctx, admin, f.acme, engine.ScanInput{Profile: "win-domain-controller"}); err != nil {
		t.Fatal(err)
	}
	it := f.item(admin, "win.dc.kerberos-types")
	if it.Tier != fix.T3 || it.ApplyBlocked != "" || len(it.Guards) != 0 {
		t.Fatalf("the item: tier %s, blocked %q, guards %v", it.Tier, it.ApplyBlocked, it.Guards)
	}
	if len(it.Preconditions) == 0 || !strings.Contains(strings.Join(it.Preconditions, " "), "EasyRMM Compliance - Domain Controllers") ||
		!strings.Contains(strings.Join(it.Preconditions, " "), "SupportedEncryptionTypes = 24") {
		t.Errorf("the preview does not say what is written and where: %v", it.Preconditions)
	}
	apply := fix.ApplyInput{ItemIDs: []uuid.UUID{it.ID}, Agreement: fix.Agreement{Agreed: true, Typed: "HQ-WIN"}}

	// Not the chosen controller: refused before anything is recorded.
	for name, ids := range map[string][]uuid.UUID{"none chosen": nil, "another chosen": {uuid.New()}} {
		chosen.ids = ids
		_, err := f.fix.Apply(f.ctx, admin, f.acme, apply)
		var e *apperr.Error
		if !errors.As(err, &e) || e.Code != "not_chosen" {
			t.Fatalf("%s: %v", name, err)
		}
		if f.n(`SELECT count(*) FROM jobs`) != 0 || f.n(`SELECT count(*) FROM compliance_fix_agreements`) != 0 {
			t.Fatalf("%s: a job or an agreement was made", name)
		}
	}

	// The chosen controller: the module's compliance action is the job, with the setting; the item applies.
	chosen.ids = []uuid.UUID{f.win}
	out, err := f.fix.Apply(f.ctx, admin, f.acme, apply)
	if err != nil || len(out) != 1 || out[0].State != fix.StateApplying || out[0].ApplyJobID == nil {
		t.Fatalf("%+v, %#v", out, err)
	}
	if got := f.str(`SELECT winmod->>'action' FROM jobs WHERE id = $1`, *out[0].ApplyJobID); got != "group_policy.dc_compliance_apply" {
		t.Errorf("the job's action: %q", got)
	}
	if f.n(`SELECT count(*) FROM audit_log WHERE action = 'winmod.group_policy.dc_compliance_apply' AND details->'params'->>'setting' = 'dc-kerberos-types'`) != 1 {
		t.Error("the action's audit row does not hold the setting")
	}

	// A security-template setting on a controller: not offered, with the exact path.
	if _, err := f.eng.StartScan(f.ctx, admin, f.acme, engine.ScanInput{Profile: "win-server-baseline"}); err != nil {
		t.Fatal(err)
	}
	minLen := f.item(admin, "win.accounts.min-length")
	deny := f.item(admin, "win.accounts.deny-network")
	if !strings.Contains(minLen.ApplyBlocked, "Group Policy Management") || !strings.Contains(minLen.ApplyBlocked, "Account Policies > Password Policy > Minimum password length") {
		t.Errorf("min length: %q", minLen.ApplyBlocked)
	}
	if !strings.Contains(deny.ApplyBlocked, "User Rights Assignment > Deny access to this computer from the network") {
		t.Errorf("deny network: %q", deny.ApplyBlocked)
	}
	if _, err := f.fix.Apply(f.ctx, admin, f.acme, fix.ApplyInput{ItemIDs: []uuid.UUID{minLen.ID}, Agreement: fix.Agreement{Agreed: true}}); err == nil {
		t.Error("a security template setting was applied on a domain controller")
	} else {
		code(t, err, "not_offered")
	}
}

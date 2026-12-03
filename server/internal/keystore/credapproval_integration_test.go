//go:build integration

package keystore_test

import (
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Where the two-person rule is on, an export needs a request that another
// person approved; the approval is the requester's, is spent by one export and
// is refused for anyone else.
func TestCredentialExportNeedsASecondPersonWhereTheRuleIsOn(t *testing.T) {
	r := readFx(t)
	asker, actx := r.person("asker@example.com", rbac.RoleOrgAdmin, rbac.RoleKeyApprover)
	approver, bctx := r.person("approver@example.com", rbac.RoleOrgAdmin, rbac.RoleKeyApprover)
	plain, pctx := r.person("plain@example.com", rbac.RoleOrgAdmin)
	makeCreds(t, r)
	for _, c := range []uuid.UUID{actx.Value(ctxUser{}).(uuid.UUID), bctx.Value(ctxUser{}).(uuid.UUID), pctx.Value(ctxUser{}).(uuid.UUID)} {
		r.step.set(c, true)
	}

	// Rule off: no request is made and none is needed.
	if _, err := r.svc.RequestCredentialExport(actx, asker, r.acme, "offboarding"); !isCode(err, "approval_not_needed") {
		t.Fatalf("a request with the rule off: %v", err)
	}
	if _, err := r.svc.ExportCredentials(actx, asker, r.acme, exportPass, uuid.Nil); err != nil {
		t.Fatalf("an export with the rule off: %v", err)
	}

	r.exec(`INSERT INTO keystore_org_settings (organization_id, two_person) VALUES ($1, true)
		ON CONFLICT (organization_id) DO UPDATE SET two_person = true`, r.acme)
	if needs, err := r.svc.ExportNeedsApproval(actx, asker, r.acme); err != nil || !needs {
		t.Fatalf("needs approval: %v %v", needs, err)
	}
	if _, err := r.svc.ExportCredentials(actx, asker, r.acme, exportPass, uuid.Nil); !isCode(err, "approval_required") {
		t.Fatalf("an export with no request: %v", err)
	}
	if _, err := r.svc.RequestCredentialExport(actx, asker, r.acme, ""); err == nil {
		t.Fatal("a request with no reason")
	}
	req, err := r.svc.RequestCredentialExport(actx, asker, r.acme, "customer left")
	if err != nil || req.State != "pending" || !req.Mine || req.CanDecide {
		t.Fatalf("request: %+v %v", req, err)
	}
	// Not approved yet, and not by the asker, nor by someone who may not approve.
	if _, err := r.svc.ExportCredentials(actx, asker, r.acme, exportPass, req.ID); !isCode(err, "approval_required") {
		t.Fatalf("an export on a pending request: %v", err)
	}
	if _, err := r.svc.DecideCredentialExport(actx, asker, req.ID, true); !isCode(err, "own_request") {
		t.Fatalf("self-approval: %v", err)
	}
	if _, err := r.svc.DecideCredentialExport(pctx, plain, req.ID, true); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("approval by someone who may not approve: %v", err)
	}
	list, err := r.svc.CredentialExportRequests(bctx, approver, r.acme)
	if err != nil || len(list) != 1 || !list[0].CanDecide || list[0].Mine {
		t.Fatalf("the approver's view: %+v %v", list, err)
	}
	done, err := r.svc.DecideCredentialExport(bctx, approver, req.ID, true)
	if err != nil || done.State != "approved" || done.Approver == "" {
		t.Fatalf("approval: %+v %v", done, err)
	}
	if _, err := r.svc.DecideCredentialExport(bctx, approver, req.ID, false); !isCode(err, "request_closed") {
		t.Fatalf("a second decision: %v", err)
	}
	// Another person cannot spend it; the asker can, once.
	if _, err := r.svc.ExportCredentials(bctx, approver, r.acme, exportPass, req.ID); !isCode(err, "approval_required") {
		t.Fatalf("the approver spent the asker's approval: %v", err)
	}
	file, err := r.svc.ExportCredentials(actx, asker, r.acme, exportPass, req.ID)
	if err != nil || file.Count != 3 {
		t.Fatalf("the approved export: %v", err)
	}
	if _, err := r.svc.ExportCredentials(actx, asker, r.acme, exportPass, req.ID); !isCode(err, "approval_required") {
		t.Fatalf("a second export on one approval: %v", err)
	}
	for _, a := range []string{keystore.ActionExportRequest, keystore.ActionExportApprove, keystore.ActionCredentialExport} {
		if r.str(`SELECT count(*)::text FROM audit_log WHERE action = $1`, a) == "0" {
			t.Errorf("no %s record", a)
		}
	}

	// A denial and an old approval do not export.
	req2, _ := r.svc.RequestCredentialExport(actx, asker, r.acme, "again")
	if d, err := r.svc.DecideCredentialExport(bctx, approver, req2.ID, false); err != nil || d.State != "denied" {
		t.Fatalf("denial: %+v %v", d, err)
	}
	if _, err := r.svc.ExportCredentials(actx, asker, r.acme, exportPass, req2.ID); !isCode(err, "approval_required") {
		t.Fatalf("an export on a denied request: %v", err)
	}
	req3, _ := r.svc.RequestCredentialExport(actx, asker, r.acme, "late")
	if _, err := r.svc.DecideCredentialExport(bctx, approver, req3.ID, true); err != nil {
		t.Fatal(err)
	}
	r.exec(`UPDATE credential_export_requests SET decided_at = now() - interval '2 hours' WHERE id = $1`, req3.ID)
	if _, err := r.svc.ExportCredentials(actx, asker, r.acme, exportPass, req3.ID); !isCode(err, "approval_required") {
		t.Fatalf("an export on an approval of two hours ago: %v", err)
	}
	if _, err := r.svc.DecideCredentialExport(bctx, approver, uuid.New(), true); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("a request that is not there: %v", err)
	}
}

func isCode(err error, code string) bool {
	ae, ok := apperr.As(err)
	return ok && ae.Code == code
}

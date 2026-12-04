//go:build integration

package app_test

import (
	"net/http"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/config"
)

// TestCredentialExportApprovalAPI drives the two-person rule for a credential export through the
// console API: a request needs a step-up and a reason, only another approver decides it (with a
// step-up of their own), an approved request is spent by one export, and a denied one by none.
func TestCredentialExportApprovalAPI(t *testing.T) {
	sock := escrowKeystore(t)
	h := newHarnessWith(t, false, func(c *config.Config) { c.KeystoreSocket = sock })
	admin, totp := setUp(t, h)
	org := orgID(t, admin, "Acme")
	base := "/api/v1/organizations/" + org + "/credentials/"
	step := func(c *client, secret string) {
		c.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, secret, time.Now().Add(30*time.Second))}, nil)
	}

	var listed struct {
		NeedsApproval bool `json:"needsApproval"`
		Items         []struct {
			ID    string `json:"id"`
			State string `json:"state"`
		} `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", base+"export-requests", nil, &listed)
	if listed.NeedsApproval || len(listed.Items) != 0 {
		t.Fatalf("before the rule is on: %+v", listed)
	}
	// With the rule off there is nothing to ask for.
	step(admin, totp)
	wantStatus(t, admin.do("POST", base+"export-requests", map[string]string{"reason": "move to a new tenant"}), http.StatusConflict, "approval_not_needed")

	type approver struct {
		c      *client
		secret string
	}
	var aps []approver
	for _, email := range []string{"ann@acme.example", "ben@acme.example"} {
		invite(t, h, admin, email, []map[string]any{{"role": "org_admin", "organizationId": org}, {"role": "key_approver", "organizationId": org}})
		c := h.client()
		aps = append(aps, approver{c, c.signIn(email, "a long and unusual passphrase", "")})
	}
	admin.expect(http.StatusOK, "PUT", "/api/v1/organizations/"+org+"/keystore-settings", map[string]any{"twoPerson": true}, nil)
	admin.expect(http.StatusOK, "GET", base+"export-requests", nil, &listed)
	if !listed.NeedsApproval {
		t.Fatalf("after the rule is on: %+v", listed)
	}

	var cred struct {
		ID string `json:"id"`
	}
	admin.expect(http.StatusCreated, "POST", "/api/v1/credentials?subject=organization:"+org, map[string]any{"name": "Core switch", "kind": "login", "username": "root", "secret": "s3cret-value"}, &cred)

	// A request needs a reason; an export without an approved request is refused.
	wantStatus(t, admin.do("POST", base+"export-requests", map[string]string{"reason": ""}), http.StatusUnprocessableEntity, "validation_failed")
	if r := admin.do("POST", base+"export", map[string]string{"passphrase": "correct horse battery"}); r.status == http.StatusOK {
		t.Fatalf("an export without an approved request: %d", r.status)
	}
	var req struct {
		ID    string `json:"id"`
		State string `json:"state"`
	}
	admin.expect(http.StatusCreated, "POST", base+"export-requests", map[string]string{"reason": "move to a new tenant"}, &req)
	if req.State != "pending" || req.ID == "" {
		t.Fatalf("request: %+v", req)
	}
	admin.expect(http.StatusOK, "GET", base+"export-requests", nil, &listed)
	if len(listed.Items) != 1 || listed.Items[0].ID != req.ID {
		t.Fatalf("listed: %+v", listed)
	}

	decide := func(c *client, id, verb string) response {
		return c.do("POST", "/api/v1/credential-export-requests/"+id+"/"+verb, nil)
	}
	wantStatus(t, decide(admin, req.ID, "approve"), http.StatusForbidden, "")
	wantStatus(t, decide(aps[0].c, req.ID, "approve"), http.StatusUnauthorized, "step_up_required")
	step(aps[0].c, aps[0].secret)
	wantStatus(t, decide(aps[0].c, "00000000-0000-4000-8000-000000000099", "approve"), http.StatusNotFound, "")
	var decided struct {
		State string `json:"state"`
	}
	aps[0].c.expect(http.StatusOK, "POST", "/api/v1/credential-export-requests/"+req.ID+"/approve", nil, &decided)
	if decided.State != "approved" {
		t.Fatalf("approve: %+v", decided)
	}

	// The approved request is spent by one export, and only once.
	r := admin.do("POST", base+"export", map[string]any{"passphrase": "correct horse battery", "requestId": req.ID})
	if r.status != http.StatusOK {
		t.Fatalf("the approved export: %d %s", r.status, r.body)
	}
	if again := admin.do("POST", base+"export", map[string]any{"passphrase": "correct horse battery", "requestId": req.ID}); again.status == http.StatusOK {
		t.Fatal("an approved request was spent twice")
	}

	// A second request is denied by the other approver and then spends nothing.
	admin.expect(http.StatusCreated, "POST", base+"export-requests", map[string]string{"reason": "second try"}, &req)
	step(aps[1].c, aps[1].secret)
	aps[1].c.expect(http.StatusOK, "POST", "/api/v1/credential-export-requests/"+req.ID+"/deny", nil, &decided)
	if decided.State != "denied" {
		t.Fatalf("deny: %+v", decided)
	}
	if denied := admin.do("POST", base+"export", map[string]any{"passphrase": "correct horse battery", "requestId": req.ID}); denied.status == http.StatusOK {
		t.Fatal("a denied request was spent")
	}
	_ = cred
}

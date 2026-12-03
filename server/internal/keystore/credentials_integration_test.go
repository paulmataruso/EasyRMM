//go:build integration

package keystore_test

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

const firewallSecret = `Fw!pass "word" <1> & 'tail'\z`

func TestCredentialLifecycleAndReveal(t *testing.T) {
	r := readFx(t)
	r.person("admin@example.com", rbac.RoleOrgAdmin)
	tech, tctx := r.person("tech@example.com", rbac.RoleTechnician)
	ro, roctx := r.person("ro@example.com", rbac.RoleReadOnly)
	techID := tctx.Value(ctxUser{}).(uuid.UUID)

	x, err := r.svc.CreateCredential(tctx, tech, "site", r.hq, keystore.CredentialInput{
		Name: "Edge firewall admin", Kind: "login", Username: "admin", URL: "firewall.example.com/login", Notes: "Rack 2", Secret: firewallSecret})
	if err != nil {
		t.Fatal(err)
	}
	if !x.HasSecret || x.Username != "admin" || x.URL != "https://firewall.example.com/login" || !x.CanReveal || !x.CanManage {
		t.Fatalf("credential = %+v", x)
	}
	// A read-only person sees that it exists, not the user name, and cannot reveal.
	got, err := r.svc.GetCredential(roctx, ro, x.ID)
	if err != nil || got.Username != "" || got.CanReveal || got.CanManage || got.Name != x.Name {
		t.Fatalf("read-only view = %+v %v", got, err)
	}
	if _, err := r.svc.CreateCredential(roctx, ro, "site", r.hq, keystore.CredentialInput{Name: "x", Secret: "s"}); err == nil {
		t.Error("a read-only person made a credential")
	}
	_, err = r.svc.RevealCredential(roctx, ro, x.ID, keystore.RevealInput{Purpose: "reveal", Reason: "need it"})
	wantErrKind(t, err, apperr.KindForbidden, "read-only reveal")

	// No step-up: refused with the step-up error, and recorded as denied.
	_, err = r.svc.RevealCredential(tctx, tech, x.ID, keystore.RevealInput{Purpose: "reveal", Reason: "need it"})
	if !errors.Is(err, httpapi.ErrStepUpRequired) {
		t.Fatalf("without step-up: %v", err)
	}
	if got := r.audits(keystore.ActionCredentialReveal); !strings.Contains(got, "denied:step_up_required") {
		t.Errorf("audit = %q", got)
	}
	r.step.set(techID, true)
	if _, err := r.svc.RevealCredential(tctx, tech, x.ID, keystore.RevealInput{Purpose: "reveal"}); err == nil {
		t.Error("revealed without a reason")
	}
	if _, err := r.svc.RevealCredential(tctx, tech, x.ID, keystore.RevealInput{Purpose: "peek", Reason: "r"}); err == nil {
		t.Error("an unknown purpose was accepted")
	}
	before := r.plaintextLogged()
	res, err := r.svc.RevealCredential(tctx, tech, x.ID, keystore.RevealInput{Purpose: "reveal", Reason: "Firewall change for ticket T-9"})
	if err != nil || string(res.Secret) != firewallSecret {
		t.Fatalf("reveal = %v %v", res, err)
	}
	res.Wipe()
	if res.Secret[0] != 0 {
		t.Error("Wipe left the secret")
	}
	if r.plaintextLogged() != before+1 {
		t.Error("the keystore's log does not hold the read")
	}
	if _, err := r.svc.RevealCredential(tctx, tech, x.ID, keystore.RevealInput{Purpose: "copy", Reason: "paste into the console"}); err != nil {
		t.Fatal(err)
	}
	if got := r.audits(keystore.ActionCredentialCopy); got != "success:" {
		t.Errorf("copy audit = %q", got)
	}

	// The secret is in no list, no other answer, no term, no audit record, no
	// table but the sealed one (as ciphertext).
	list, _ := r.svc.ListCredentials(tctx, tech, "site", r.hq)
	one, _ := r.svc.GetCredential(tctx, tech, x.ID)
	b1, _ := json.Marshal(list)
	b2, _ := json.Marshal(one)
	for what, b := range map[string]string{"list": string(b1), "get": string(b2),
		"audit":  r.str(`SELECT coalesce(string_agg(details::text || action || coalesce(target_id, ''), ' '), '') FROM audit_log`),
		"terms":  r.str(`SELECT coalesce(string_agg(term, ' '), '') FROM doc_search_terms`),
		"record": r.str(`SELECT coalesce(string_agg(c::text, ' '), '') FROM credentials c`),
		"sealed": r.str(`SELECT coalesce(string_agg(encode(enc, 'escape') || encode(ciphertext, 'escape'), ' '), '') FROM credential_secrets`)} {
		if strings.Contains(b, firewallSecret) || strings.Contains(b, "Fw!") {
			t.Errorf("%s holds the secret", what)
		}
	}
	audited := r.str(`SELECT coalesce(string_agg(details::text, ' '), '') FROM audit_log WHERE action LIKE 'credential.%'`)
	if strings.Contains(audited, "Fw!") || strings.Contains(audited, "admin") || strings.Contains(audited, "Edge") {
		t.Errorf("an audit record holds a secret, a user name or a name: %s", audited)
	}
	if !strings.Contains(audited, "Firewall change for ticket T-9") {
		t.Error("the reason is not in the audit record")
	}

	// Replacing the secret: the old one is gone; the record keeps its ID.
	if _, err := r.svc.UpdateCredential(tctx, tech, x.ID, keystore.CredentialPatch{Secret: ptr("second-secret")}); err != nil {
		t.Fatal(err)
	}
	res, err = r.svc.RevealCredential(tctx, tech, x.ID, keystore.RevealInput{Purpose: "reveal", Reason: "after rotation"})
	if err != nil || string(res.Secret) != "second-secret" {
		t.Fatalf("after replacing: %v %v", res, err)
	}
	res.Wipe()

	// The reconciliation accounts for every read, so there is no alert.
	r.svc.SetClock(func() time.Time { return time.Now().Add(keystore.ReconcileGrace + time.Minute) })
	rep, err := r.svc.Reconcile(r.ctx)
	if err != nil || !rep.ChainOK || rep.Mismatch != 0 || rep.Reads < 3 {
		t.Fatalf("reconcile: %+v %v", rep, err)
	}

	// Delete.
	if err := r.svc.DeleteCredential(tctx, tech, x.ID); err != nil {
		t.Fatal(err)
	}
	if r.str(`SELECT (SELECT count(*) FROM credential_secrets)::text || (SELECT count(*) FROM doc_search_terms WHERE credential_id IS NOT NULL)::text`) != "00" {
		t.Error("a deleted credential left its secret or terms")
	}
}

func TestCredentialLinksNamesAndOrganizations(t *testing.T) {
	r := readFx(t)
	tech, tctx := r.person("tech@example.com", rbac.RoleTechnician)
	asset := r.id(`INSERT INTO assets (organization_id, site_id, name) VALUES ($1, $2, 'Core switch') RETURNING id`, r.acme, r.hq)
	foreign := r.id(`INSERT INTO assets (organization_id, site_id, name) VALUES ($1, $2, 'Globex switch') RETURNING id`, r.globex, r.gh)

	x, err := r.svc.CreateCredential(tctx, tech, "organization", r.acme, keystore.CredentialInput{
		Name: "Domain registrar login", Username: "registrar-user", Secret: "reg-secret-1",
		Links: []keystore.CredentialLink{{Kind: "asset", ID: asset}}})
	if err != nil || len(x.Links) != 1 || x.Links[0].Name != "Core switch" {
		t.Fatalf("credential with a link = %+v %v", x, err)
	}
	if _, err := r.svc.CreateCredential(tctx, tech, "organization", r.acme, keystore.CredentialInput{
		Name: "Bad link", Secret: "s", Links: []keystore.CredentialLink{{Kind: "asset", ID: foreign}}}); err == nil {
		t.Error("linked to another organization's asset")
	}
	// Validation.
	for _, in := range []keystore.CredentialInput{{Name: "", Secret: "s"}, {Name: "n", Kind: "x", Secret: "s"}, {Name: "n", Secret: ""},
		{Name: "n", Secret: strings.Repeat("a", 1001)}, {Name: "n", Secret: "a\x00b"}, {Name: "n", Secret: "s", URL: "javascript:alert(1)"}} {
		if _, err := r.svc.CreateCredential(tctx, tech, "organization", r.acme, in); err == nil {
			t.Errorf("accepted %+v", in)
		}
	}
	// A search finds it by name, and never by user name or secret.
	if n := r.str(`SELECT count(*)::text FROM doc_search_terms WHERE credential_id = $1 AND term IN ('registrar', 'domain')`, x.ID); n != "2" {
		t.Errorf("name terms = %s", n)
	}
	if n := r.str(`SELECT count(*)::text FROM doc_search_terms WHERE credential_id = $1 AND (term LIKE 'reg-%' OR term LIKE 'registrar-%' OR term LIKE '%secret%')`, x.ID); n != "0" {
		t.Errorf("terms from the user name or the secret: %s", n)
	}
	// Another organization sees nothing and learns nothing.
	gp, gctx := r.personAt("gx@example.com", rbac.RoleOrgAdmin, r.globex, uuid.Nil)
	if _, err := r.svc.GetCredential(gctx, gp, x.ID); err == nil {
		t.Error("another organization read a credential")
	}
	_, err = r.svc.RevealCredential(gctx, gp, x.ID, keystore.RevealInput{Purpose: "reveal", Reason: "x"})
	wantErrKind(t, err, apperr.KindNotFound, "other organization's reveal")
	if r.str(`SELECT count(*)::text FROM audit_log WHERE action = 'credential.reveal'`) != "0" {
		t.Error("a caller who cannot see a credential left a record")
	}
	// A site-scoped technician reads the site's credentials, not the organization's.
	site, sctx := r.personAt("site@example.com", rbac.RoleTechnician, r.acme, r.hq)
	if _, err := r.svc.GetCredential(sctx, site, x.ID); err == nil {
		t.Error("a site technician read an organization credential")
	}
}

func TestCredentialReadLimitsAndNotice(t *testing.T) {
	r := readFx(t)
	r.person("admin@example.com", rbac.RoleOrgAdmin)
	tech, tctx := r.person("tech@example.com", rbac.RoleTechnician, rbac.RoleKeyReader)
	r.step.set(tctx.Value(ctxUser{}).(uuid.UUID), true)
	x, err := r.svc.CreateCredential(tctx, tech, "organization", r.acme, keystore.CredentialInput{Name: "Wi-Fi", Kind: "wifi_key", Secret: "wifi-key-1"})
	if err != nil {
		t.Fatal(err)
	}
	for i := range keystore.CredUserReads {
		res, err := r.svc.RevealCredential(tctx, tech, x.ID, keystore.RevealInput{Purpose: "copy", Reason: "again"})
		if err != nil {
			t.Fatalf("read %d: %v", i, err)
		}
		res.Wipe()
	}
	_, err = r.svc.RevealCredential(tctx, tech, x.ID, keystore.RevealInput{Purpose: "copy", Reason: "again"})
	ae, ok := apperr.As(err)
	if !ok || ae.Kind != apperr.KindTooMany || ae.Code != "credential_read_limit" {
		t.Fatalf("the 21st read: %v", err)
	}
	r.mail.waitFor(t, 1) // the organization's administrator is told
	if !strings.Contains(r.mail.text[0], "limit") {
		t.Errorf("notice = %q", r.mail.text[0])
	}
	// Refusals are recorded at most once per caller, action and target.
	for range 5 {
		_, _ = r.svc.RevealCredential(tctx, tech, x.ID, keystore.RevealInput{Purpose: "copy", Reason: "again"})
	}
	if n := r.str(`SELECT count(*)::text FROM audit_log WHERE action = 'credential.copy' AND outcome = 'denied'`); n != "1" {
		t.Errorf("%s denied records, want 1", n)
	}
	// Credential reads do not use up the keystore's room for recovery keys.
	if _, err := r.read(tech, tctx, goodReason); err != nil {
		t.Errorf("a recovery-key read after 20 credential reads: %v", err)
	}
}

func TestCredentialRecordRefusesAnotherCredentialsSecret(t *testing.T) {
	r := readFx(t)
	tech, tctx := r.person("tech@example.com", rbac.RoleTechnician)
	r.step.set(tctx.Value(ctxUser{}).(uuid.UUID), true)
	a, _ := r.svc.CreateCredential(tctx, tech, "organization", r.acme, keystore.CredentialInput{Name: "A", Secret: "secret-of-a"})
	b, _ := r.svc.CreateCredential(tctx, tech, "organization", r.acme, keystore.CredentialInput{Name: "B", Secret: "secret-of-b"})
	// Copy A's sealed record over B's: it does not open, since it is bound to A.
	r.exec(`UPDATE credential_secrets SET enc = (SELECT enc FROM credential_secrets WHERE credential_id = $1),
		ciphertext = (SELECT ciphertext FROM credential_secrets WHERE credential_id = $1) WHERE credential_id = $2`, a.ID, b.ID)
	if _, err := r.svc.RevealCredential(tctx, tech, b.ID, keystore.RevealInput{Purpose: "reveal", Reason: "x"}); err == nil {
		t.Fatal("a record sealed for another credential opened")
	}
}

// personAt is person for one role at an organization or, with a site, at that site.
func (r *reader) personAt(email string, role rbac.Role, org, site uuid.UUID) (access.Caller, context.Context) {
	r.t.Helper()
	id := r.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	a := rbac.Assignment{Role: role, OrganizationID: org, SiteID: site}
	if site == uuid.Nil {
		r.exec(`INSERT INTO role_assignments (user_id, role, organization_id) VALUES ($1, $2, $3)`, id, role, org)
	} else {
		r.exec(`INSERT INTO role_assignments (user_id, role, organization_id, site_id) VALUES ($1, $2, $3, $4)`, id, role, org, site)
	}
	p, err := rbac.NewPrincipal(id, []rbac.Assignment{a})
	if err != nil {
		r.t.Fatal(err)
	}
	c := access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email})
	return c, context.WithValue(r.ctx, ctxUser{}, id)
}

func wantErrKind(t *testing.T, err error, kind apperr.Kind, what string) {
	t.Helper()
	if ae, ok := apperr.As(err); !ok || ae.Kind != kind {
		t.Fatalf("%s: got %v, want kind %d", what, err, kind)
	}
}

func ptr[T any](v T) *T { return &v }

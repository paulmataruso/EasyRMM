//go:build integration

package keystore_test

import (
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A controller's account is opened for the reader job only: the system alone
// may ask, a credential of another kind is refused, each opening is audited
// without the secret, and a credential a controller uses is not deleted.
func TestControllerAccountForTheReader(t *testing.T) {
	r := readFx(t)
	tech, tctx := r.person("tech@example.com", rbac.RoleTechnician)
	x, err := r.svc.CreateCredential(tctx, tech, "site", r.hq, keystore.CredentialInput{Name: "iDRAC", Kind: keystore.KindBMC, Username: "readonly", Secret: "bmc-secret-1"})
	if err != nil {
		t.Fatal(err)
	}
	login, _ := r.svc.CreateCredential(tctx, tech, "site", r.hq, keystore.CredentialInput{Name: "Firewall", Kind: "login", Username: "a", Secret: "s"})
	sys := access.System("bmc reader")
	reader := uuid.New()

	_, err = r.svc.ReadForReader(tctx, tech, x.ID, reader)
	wantErrKind(t, err, apperr.KindForbidden, "a person asking for the reader's read")
	_, err = r.svc.ReadForReader(r.ctx, sys, login.ID, reader)
	wantErrKind(t, err, apperr.KindConflict, "a login is not a controller account")

	before := r.plaintextLogged()
	a, err := r.svc.ReadForReader(r.ctx, sys, x.ID, reader)
	if err != nil || a.Username != "readonly" || string(a.Secret) != "bmc-secret-1" {
		t.Fatalf("account = %+v %v", a, err)
	}
	a.Wipe()
	if a.Secret[0] != 0 {
		t.Error("Wipe left the secret")
	}
	if r.plaintextLogged() != before+1 {
		t.Error("the keystore's log does not hold the read")
	}
	if got := r.audits(keystore.ActionCredentialReveal); got != "success:" {
		t.Errorf("audit = %q", got)
	}
	if n := r.str(`SELECT count(*) FROM audit_log WHERE details::text LIKE '%bmc-secret-1%'`); n != "0" {
		t.Error("the secret is in the audit log")
	}

	// A controller always belongs to a device (migration 00188).
	srv := r.device(r.acme, r.hq, "srv", "other")
	r.exec(`INSERT INTO bmcs (organization_id, site_id, name, address, credential_id, device_id) VALUES ($1, $2, 'srv', '10.0.0.5', $3, $4)`, r.acme, r.hq, x.ID, srv)
	wantErrKind(t, r.svc.DeleteCredential(tctx, tech, x.ID), apperr.KindConflict, "deleting an account in use")
}

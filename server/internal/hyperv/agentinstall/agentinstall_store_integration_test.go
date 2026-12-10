//go:build integration

package agentinstall

import (
	"context"
	"crypto/rand"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/rdpcreds"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
)

// The saved-account store's guest accounts of the host's levels are the install's account: opened for one use in the person's own stepped-up
// session, and never a credential saved for the host itself.
func TestSavedAccountStoreIsTheResolver(t *testing.T) {
	f := newFix(t)
	principals := map[uuid.UUID]*rbac.Principal{f.admin.Principal.UserID: f.admin.Principal}
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: key})
	if err != nil {
		t.Fatal(err)
	}
	store := rdpcreds.New(f.db, audit.New(f.db, nil), sealer, func(_ context.Context, id uuid.UUID) (*rbac.Principal, error) { return principals[id], nil })
	f.svc.SetResolver(NewSavedAccounts(store))
	session := func(stepped string) uuid.UUID {
		tok := make([]byte, 32)
		_, _ = rand.Read(tok)
		return f.id(`INSERT INTO sessions (token_hash, user_id, state, idle_expires_at, expires_at, stepped_up_at)
			VALUES ($1, $2, 'active', now() + interval '1 hour', now() + interval '8 hours', now() - $3::interval) RETURNING id`, tok, f.admin.Principal.UserID, stepped)
	}
	check := func(web uuid.UUID) error {
		_, err := f.svc.Check(f.ctx, f.admin, CheckInput{WebSession: web, Host: f.host, VMID: f.vm, ServerURL: serverURL})
		return err
	}
	fresh := session("10 seconds")
	if code(check(fresh)) != "account_needed" {
		t.Fatal("an account was found in an empty store")
	}
	// A credential saved for the host itself is the host's own sign-in, not the guests': it is not used.
	if _, err := store.Save(f.ctx, f.admin, f.host, rdpcreds.SaveInput{Label: "host", Username: "hostadmin", Password: []byte("host-pw")}); err != nil {
		t.Fatal(err)
	}
	if code(check(fresh)) != "account_needed" {
		t.Fatal("the host's own credential was used for a guest")
	}
	// A host account is for the host's console, not for a guest.
	if _, err := store.SaveAccount(f.ctx, f.admin, rdpcreds.Target{Level: rdpcreds.LevelOrganization, ID: f.org}, rdpcreds.AccountHost,
		rdpcreds.SaveInput{Label: "host admin", Username: "hv", Password: []byte("hv-pw")}); err != nil {
		t.Fatal(err)
	}
	if code(check(fresh)) != "account_needed" {
		t.Fatal("a host account was used for a guest")
	}
	if _, err := store.SaveAccount(f.ctx, f.admin, rdpcreds.Target{Level: rdpcreds.LevelSite, ID: f.site1}, rdpcreds.AccountGuest,
		rdpcreds.SaveInput{Label: "guest admin", Domain: "CORP", Username: "vm-admin", Password: []byte("vm-pw-1")}); err != nil {
		t.Fatal(err)
	}
	if err := check(fresh); err != nil {
		t.Fatal(err)
	}
	if c := f.jobs.last(actionPreflight); c == nil || c.params["guestUser"] != `CORP\vm-admin` || c.params["guestPassword"] != "vm-pw-1" {
		t.Fatalf("%+v", c)
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'rdp_credential.used'`) != 1 {
		t.Error("the use of the saved account was not audited")
	}
	// A session that has not stepped up lately may not open it: the install asks for an account instead.
	if code(check(session("2 hours"))) != "account_needed" {
		t.Error("a stale session opened a saved account")
	}
}

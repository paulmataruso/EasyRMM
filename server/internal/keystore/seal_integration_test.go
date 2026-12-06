//go:build integration

package keystore_test

import (
	"bytes"
	"context"
	"crypto/rand"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// newKey is a private key's worth of bytes: 8 KiB, the most a key holds.
func newKey(t *testing.T, n int) []byte {
	t.Helper()
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		t.Fatal(err)
	}
	return b
}

// storeKey seals a key as the system does and stores it as a credential.
func (s *setupFx) storeKey(org uuid.UUID, kind, name string, secret []byte) (*keystore.Credential, error) {
	sys := access.System("test")
	id := uuid.New()
	sealed, err := s.svc.SealForSystem(s.ctx, sys, org, id, secret)
	if err != nil {
		return nil, err
	}
	return s.svc.StoreSealedCredential(s.ctx, sys, keystore.SealedCredential{ID: id, Org: org, Name: name, Kind: kind, Sealed: *sealed})
}

// readyKeystore sets a passphrase keystore up and proves its recovery.
func (s *setupFx) readyKeystore() (access.Caller, context.Context) {
	s.t.Helper()
	admin, ctx := s.super("root@example.com")
	if _, err := s.svc.SetUp(ctx, admin, keystore.ModePassphrase, []byte(setupPass)); err != nil {
		s.t.Fatal(err)
	}
	if _, err := s.svc.RecoveryBundle(ctx, admin, 1); err != nil {
		s.t.Fatal(err)
	}
	if _, err := s.svc.ConfirmRecovery(ctx, admin, 1); err != nil {
		s.t.Fatal(err)
	}
	return admin, ctx
}

// TestSealWhileTheKeystoreIsSealed is the defect of the owner's host: the
// keystore is sealed after every restart, and sealing a new secret used to
// fail with it, even though sealing needs the organization's public key only.
func TestSealWhileTheKeystoreIsSealed(t *testing.T) {
	s := newSetupFx(t, true)
	admin, actx := s.readyKeystore()
	globex := s.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)

	rd, err := s.svc.ReadinessOf(s.ctx, admin, s.acme)
	if err != nil || rd.State != keystore.ReadinessReady || rd.OrgCredentialKey || !rd.CanSeal || !rd.CanOpen {
		t.Fatalf("ready, no org key: %+v %v", rd, err)
	}

	// While ready: the first key is made, and an 8 KiB key goes in.
	big := newKey(t, 8192)
	first, err := s.storeKey(s.acme, keystore.KindSSHKey, "deploy key", big)
	if err != nil || first.Kind != keystore.KindSSHKey || !first.HasSecret {
		t.Fatalf("storing while ready: %+v %v", first, err)
	}
	if _, err := s.storeKey(s.acme, keystore.KindSSHKey, "too big", newKey(t, 8193)); err == nil {
		t.Error("a secret over 8,192 bytes was sealed")
	}

	// Sealed: the keystore restarts and waits for its passphrase.
	s.restart()
	s.svc.RefreshStatus(s.ctx)
	rd, err = s.svc.ReadinessOf(s.ctx, admin, s.acme)
	if err != nil || rd.State != keystore.ReadinessSealed || !rd.OrgCredentialKey || !rd.CanSeal || rd.CanOpen {
		t.Fatalf("sealed, org key exists: %+v %v", rd, err)
	}
	rd, _ = s.svc.ReadinessOf(s.ctx, admin, globex)
	if rd.State != keystore.ReadinessSealed || rd.OrgCredentialKey || rd.CanSeal || rd.CanOpen {
		t.Fatalf("sealed, no org key: %+v", rd)
	}

	// Sealing and storing still work with the org's key, for the system's own
	// stores and for a person's credential.
	second, err := s.storeKey(s.acme, keystore.KindCABackup, "CA password", []byte("Gx7!long-generated-password"))
	if err != nil {
		t.Fatalf("storing while sealed: %v", err)
	}
	oa, octx := s.person("oa2@example.com", rbac.RoleOrgAdmin)
	if _, err := s.svc.CreateCredential(octx, oa, "organization", s.acme, keystore.CredentialInput{Name: "Wi-Fi", Kind: "wifi_key", Secret: "hunter2-hunter2"}); err != nil {
		t.Fatalf("a person's credential while sealed: %v", err)
	}
	if _, err := s.svc.UpdateCredential(octx, oa, second.ID, keystore.CredentialPatch{Notes: ptr("kept")}); err != nil {
		t.Fatalf("updating the record while sealed: %v", err)
	}

	// An organization with no key cannot get one while sealed, and a secret is
	// not left half stored.
	_, err = s.storeKey(globex, keystore.KindSSHKey, "no key", []byte("x"))
	if ae, ok := apperr.As(err); !ok || ae.Code != "keystore_needs_open" {
		t.Fatalf("no org key while sealed: %v", err)
	}
	if n := s.str(`SELECT count(*)::text FROM credentials WHERE organization_id = $1`, globex); n != "0" {
		t.Fatalf("%s credentials left in the organization with no key", n)
	}

	// Opening a secret still needs the open keystore.
	sys := access.System("restore")
	_, err = s.svc.ReadForJob(s.ctx, sys, first.ID, []string{keystore.KindSSHKey}, "ssh_restore", nil)
	wantErrKind(t, err, apperr.KindUnavailable, "reading a key while sealed")
	_, err = s.svc.RevealCredential(octx, oa, first.ID, keystore.RevealInput{Purpose: "reveal", Reason: "restore"})
	if err == nil {
		t.Fatal("revealed a key while sealed")
	}

	// A key that is not the active one is refused (a rotation, a stale job).
	id := uuid.New()
	sealed, err := s.svc.SealForSystem(s.ctx, sys, s.acme, id, []byte("secret"))
	if err != nil {
		t.Fatal(err)
	}
	stale := *sealed
	stale.KeyID = uuid.New()
	_, err = s.svc.StoreSealedCredential(s.ctx, sys, keystore.SealedCredential{ID: id, Org: s.acme, Name: "stale", Kind: keystore.KindSSHKey, Sealed: stale})
	if ae, ok := apperr.As(err); !ok || ae.Code != "key_rotated" {
		t.Fatalf("a key that is not active: %v", err)
	}
	if _, err := s.svc.StoreSealedCredential(s.ctx, sys, keystore.SealedCredential{ID: id, Org: s.acme, Name: "ok", Kind: keystore.KindSSHKey, Sealed: *sealed}); err != nil {
		t.Fatal(err)
	}
	// Another organization's active key does not do either.
	_, err = s.svc.StoreSealedCredential(s.ctx, sys, keystore.SealedCredential{ID: uuid.New(), Org: globex, Name: "cross", Kind: keystore.KindSSHKey, Sealed: *sealed})
	wantErrKind(t, err, apperr.KindConflict, "another organization's key")
	// A person who is not the system seals nothing for the system.
	_, err = s.svc.SealForSystem(octx, oa, s.acme, uuid.New(), []byte("x"))
	wantErrKind(t, err, apperr.KindForbidden, "a person asking SealForSystem")

	// Open again: the 8 KiB key comes back exactly, the audit accounts for it,
	// and a job may open only the kinds it names.
	if _, err := s.svc.Unseal(actx, admin, []byte(setupPass)); err != nil {
		t.Fatal(err)
	}
	s.svc.RefreshStatus(s.ctx)
	got, err := s.svc.ReadForJob(s.ctx, sys, first.ID, []string{keystore.KindSSHKey}, "ssh_restore", map[string]any{"device": uuid.New().String()})
	if err != nil || !bytes.Equal(got.Secret, big) || got.Kind != keystore.KindSSHKey {
		t.Fatalf("8 KiB round trip: %v", err)
	}
	got.Wipe()
	_, err = s.svc.ReadForJob(s.ctx, sys, first.ID, []string{keystore.KindCABackup}, "ca_restore", nil)
	if !errors.Is(err, keystore.ErrWrongKind) {
		t.Fatalf("a job that names another kind: %v", err)
	}
	_, err = s.svc.ReadForJob(octx, oa, first.ID, []string{keystore.KindSSHKey}, "ssh_restore", nil)
	wantErrKind(t, err, apperr.KindForbidden, "a person calling ReadForJob")
	if n := s.str(`SELECT count(*)::text FROM audit_log WHERE action = 'credential.reveal' AND details->>'purpose' = 'ssh_restore' AND outcome = 'success'`); n != "1" {
		t.Fatalf("%s audit records of the job's read", n)
	}
	if n := s.str(`SELECT count(*)::text FROM audit_log WHERE details::text LIKE '%' || 'Gx7!long' || '%'`); n != "0" {
		t.Fatalf("the backup password is in %s audit records", n)
	}
	s.svc.SetClock(func() time.Time { return time.Now().Add(keystore.ReconcileGrace + time.Minute) })
	rep, err := s.svc.Reconcile(s.ctx)
	if err != nil || !rep.ChainOK || rep.Mismatch != 0 || rep.Reads < 1 {
		t.Fatalf("reconcile: %+v %v", rep, err)
	}
}

// TestKeyKindsRevealPermissions: a private key is read with the right to
// harden a computer, a CA backup's password with the right to manage the CA,
// and a typed credential as before. A kind the system makes is not typed into
// the documentation, and a computer's host keys stay out of the list.
func TestKeyKindsRevealPermissions(t *testing.T) {
	s := newSetupFx(t, true)
	s.readyKeystore()
	tech, tctx := s.person("tech@example.com", rbac.RoleTechnician)
	site, sctx := s.person("site@example.com", rbac.RoleSiteAdmin)
	org, octx := s.person("org@example.com", rbac.RoleOrgAdmin)
	for _, c := range []access.Caller{tech, site, org} {
		s.step.set(c.Actor.ID, true)
	}
	ssh, err := s.storeKey(s.acme, keystore.KindSSHKey, "library key", []byte("-----BEGIN OPENSSH "+"PRIVATE KEY-----"))
	if err != nil {
		t.Fatal(err)
	}
	host, _ := s.storeKey(s.acme, keystore.KindSSHHostKey, "host key", []byte("host-key-bytes"))
	ca, _ := s.storeKey(s.acme, keystore.KindCABackup, "CA backup", []byte("backup-password"))
	in := keystore.RevealInput{Purpose: "reveal", Reason: "restore"}

	if _, err := s.svc.RevealCredential(tctx, tech, ssh.ID, in); err == nil {
		t.Error("a technician revealed an SSH key")
	}
	if got, _ := s.svc.GetCredential(tctx, tech, ssh.ID); got == nil || got.CanReveal {
		t.Errorf("a technician's view of an SSH key: %+v", got)
	}
	if r, err := s.svc.RevealCredential(sctx, site, ssh.ID, in); err != nil || string(r.Secret) != "-----BEGIN OPENSSH PRIVATE KEY-----" {
		t.Errorf("a site administrator's reveal of an SSH key: %v", err)
	}
	if _, err := s.svc.RevealCredential(sctx, site, ca.ID, in); err == nil {
		t.Error("a site administrator revealed a CA backup password")
	}
	if r, err := s.svc.RevealCredential(octx, org, ca.ID, in); err != nil || string(r.Secret) != "backup-password" {
		t.Errorf("an organization administrator's reveal of a CA backup password: %v", err)
	}
	if got := s.audits(keystore.ActionCredentialReveal); got != "denied:no_permission,success:,denied:no_permission,success:" {
		t.Errorf("reveal audit: %s", got)
	}

	// Typed credentials stay as they were: a technician reveals a login.
	login, err := s.svc.CreateCredential(tctx, tech, "organization", s.acme, keystore.CredentialInput{Name: "Router", Username: "a", Secret: "pw"})
	if err != nil {
		t.Fatal(err)
	}
	if r, err := s.svc.RevealCredential(tctx, tech, login.ID, in); err != nil || string(r.Secret) != "pw" {
		t.Errorf("a technician's reveal of a login: %v", err)
	}
	// The documentation panel does not make or change key kinds, nor a login larger than 1,000 bytes.
	for _, kind := range []string{keystore.KindSSHKey, keystore.KindSSHHostKey, keystore.KindCABackup} {
		_, err := s.svc.CreateCredential(octx, org, "organization", s.acme, keystore.CredentialInput{Name: "typed", Kind: kind, Secret: "x"})
		wantErrKind(t, err, apperr.KindInvalid, "typing a "+kind)
	}
	_, err = s.svc.CreateCredential(octx, org, "organization", s.acme, keystore.CredentialInput{Name: "big", Secret: string(bytes.Repeat([]byte("a"), 1001))})
	wantErrKind(t, err, apperr.KindInvalid, "a login of 1,001 bytes")
	k := keystore.KindSSHKey
	_, err = s.svc.UpdateCredential(octx, org, login.ID, keystore.CredentialPatch{Kind: &k})
	wantErrKind(t, err, apperr.KindInvalid, "turning a login into a key")

	// Host keys are left out of the list unless asked for.
	list, _ := s.svc.ListCredentials(octx, org, "organization", s.acme)
	for _, x := range list {
		if x.ID == host.ID {
			t.Error("a host key is in the default list")
		}
	}
	all, _ := s.svc.ListCredentialsWith(octx, org, "organization", s.acme, true)
	var found bool
	for _, x := range all {
		found = found || x.ID == host.ID
	}
	if !found || len(all) != len(list)+1 {
		t.Errorf("the list with host keys: %d, without: %d", len(all), len(list))
	}
}

// TestDevScopeStopsAutomaticSealing: the system seals nothing for an
// organization outside the dev-scope guard.
func TestDevScopeStopsAutomaticSealing(t *testing.T) {
	s := newSetupFx(t, true)
	s.readyKeystore()
	other := s.id(`INSERT INTO organizations (name) VALUES ('Other') RETURNING id`)
	defer devscope.Set(other)()
	_, err := s.storeKey(s.acme, keystore.KindSSHKey, "k", []byte("x"))
	if ae, ok := apperr.As(err); !ok || ae.Code != "outside_dev_scope" {
		t.Fatalf("outside the scope: %v", err)
	}
	if _, err := s.storeKey(other, keystore.KindSSHKey, "k", []byte("x")); err != nil {
		t.Fatalf("inside the scope: %v", err)
	}
}

// TestExportOfManyKeys: a batch of 8 KiB keys goes through the keystore's
// socket within its message size, comes back out of an import, and the
// import holds a key to its kind's limit.
func TestExportOfManyKeys(t *testing.T) {
	s := newSetupFx(t, true)
	s.readyKeystore()
	org, octx := s.person("org@example.com", rbac.RoleOrgAdmin)
	s.step.set(org.Actor.ID, true)
	keys := map[string][]byte{}
	for i := range 40 {
		k := newKey(t, 8192)
		x, err := s.storeKey(s.acme, keystore.KindSSHKey, "key "+string(rune('a'+i%26))+string(rune('a'+i/26)), k)
		if err != nil {
			t.Fatal(err)
		}
		keys[x.Name] = k
	}
	if _, err := s.storeKey(s.acme, keystore.KindCABackup, "small", []byte("p")); err != nil {
		t.Fatal(err)
	}
	const pass = "export passphrase 12345"
	file, err := s.svc.ExportCredentials(octx, org, s.acme, pass, uuid.Nil)
	if err != nil || file.Count != 41 {
		t.Fatalf("export: %+v %v", file, err)
	}
	globex := s.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	gr, gctx := s.person("g@example.com", rbac.RoleSuperAdmin)
	s.step.set(gr.Actor.ID, true)
	res, err := s.svc.ImportCredentials(gctx, gr, globex, file, pass, false)
	if err != nil || res.Created != 41 {
		t.Fatalf("import: %+v %v", res, err)
	}
	rows := s.str(`SELECT count(*)::text FROM credentials c JOIN credential_secrets s ON s.credential_id = c.id WHERE c.organization_id = $1 AND octet_length(s.ciphertext) = 8208`, globex)
	if rows != "40" {
		t.Fatalf("%s imported keys of 8 KiB", rows)
	}
	// The imported key opens, in its new organization.
	id := uuid.MustParse(s.str(`SELECT id::text FROM credentials WHERE organization_id = $1 AND name = 'key aa'`, globex))
	got, err := s.svc.ReadForJob(s.ctx, access.System("t"), id, []string{keystore.KindSSHKey}, "t", nil)
	if err != nil || !bytes.Equal(got.Secret, keys["key aa"]) {
		t.Fatalf("an imported key: %v", err)
	}
}

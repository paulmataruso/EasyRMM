//go:build integration

package keystore_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/keystored"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

const setupPass = "a passphrase typed into the console"

// setupFx is a new deployment's keystore: a real keystore process's code on a
// real socket, never set up, on a host without a TPM.
type setupFx struct {
	*fx
	step         *stepper
	state        string
	consoleSetup bool
}

func newSetupFx(t *testing.T, consoleSetup bool) *setupFx {
	t.Helper()
	inst := testdb.New(t)
	f := &fx{t: t, ctx: context.Background(), db: inst.DB}
	dir, err := os.MkdirTemp("", "ks-setup")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	f.dir, f.sock = dir, filepath.Join(dir, "ks.sock")
	s := &setupFx{fx: f, step: &stepper{ok: map[uuid.UUID]bool{}}, state: filepath.Join(dir, "state"), consoleSetup: consoleSetup}
	s.start()
	t.Cleanup(s.stopKeystore)
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	f.svc = keystore.New(f.db, audit.New(f.db, nil), &keystore.Client{Path: f.sock, Timeout: 30 * time.Second}, jobkeys.Static(priv), slog.New(slog.DiscardHandler))
	f.svc.SetStepUp(s.step)
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	return s
}

// start opens the keystore's state and serves it, as the process does at its start.
func (s *setupFx) start() {
	s.t.Helper()
	ks, err := keystored.Open(keystored.Options{Dir: s.state, HasTPM: func() bool { return false }})
	if err != nil {
		s.t.Fatal(err)
	}
	s.ks = ks
	ln, err := keystored.Listen(s.sock, 0o660)
	if err != nil {
		s.t.Fatal(err)
	}
	uid := uint32(os.Getuid()) //nolint:gosec // a uid
	s.srv = &keystored.Server{KS: ks, ServiceUIDs: []uint32{uid}, AdminUID: uid, ConsoleSetup: s.consoleSetup}
	ctx, cancel := context.WithCancel(context.Background())
	s.stop, s.done = cancel, make(chan struct{})
	go func() { _ = s.srv.Serve(ctx, ln, nil); close(s.done) }()
}

func (s *setupFx) stopKeystore() {
	s.stopSocket()
	if s.ks != nil {
		s.ks.Close()
		s.ks = nil
	}
}

// restart is the keystore's container starting again.
func (s *setupFx) restart() {
	s.stopKeystore()
	s.start()
}

// person makes a user with the role (a super administrator's is the
// platform's; any other is at Acme) and the caller and context of a request
// of theirs.
func (s *setupFx) person(email string, role rbac.Role) (access.Caller, context.Context) {
	s.t.Helper()
	id := s.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	a := rbac.Assignment{Role: role}
	if role == rbac.RoleSuperAdmin {
		s.exec(`INSERT INTO role_assignments (user_id, role) VALUES ($1, $2)`, id, role)
	} else {
		a.OrganizationID = s.acme
		s.exec(`INSERT INTO role_assignments (user_id, role, organization_id) VALUES ($1, $2, $3)`, id, role, s.acme)
	}
	p, err := rbac.NewPrincipal(id, []rbac.Assignment{a})
	if err != nil {
		s.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email}), context.WithValue(s.ctx, ctxUser{}, id)
}

// super is a super administrator who has stepped up.
func (s *setupFx) super(email string) (access.Caller, context.Context) {
	c, ctx := s.person(email, rbac.RoleSuperAdmin)
	s.step.set(c.Actor.ID, true)
	return c, ctx
}

func (s *setupFx) audits(action string) string {
	return s.str(`SELECT coalesce(string_agg(outcome || ':' || coalesce(details->>'code', ''), ',' ORDER BY id), '') FROM audit_log WHERE action = $1`, action)
}

// kindOf is the kind and code of an error the console is shown, and the
// field's message when it names one.
func kindOf(err error, field string) (apperr.Kind, string, string) {
	e, ok := apperr.As(err)
	if !ok {
		return 0, "", ""
	}
	return e.Kind, e.Code, e.Fields[field]
}

// TestKeystoreSetUpFromTheConsole: a new keystore is set up, its bundle
// downloaded and its recovery proved with no command at the host; only a
// platform administrator who has stepped up may, each act is audited, and no
// audit record holds the passphrase or the recovery code.
func TestKeystoreSetUpFromTheConsole(t *testing.T) {
	s := newSetupFx(t, true)
	orgAdmin, octx := s.person("org-admin@example.com", rbac.RoleOrgAdmin)
	s.step.set(orgAdmin.Actor.ID, true)
	admin, ctx := s.person("root@example.com", rbac.RoleSuperAdmin)

	st, err := s.svc.Platform(ctx, admin)
	if err != nil || st.State != keystore.StateUninitialised || !st.ConsoleSetup || st.TPMAvailable {
		t.Fatalf("a new keystore: %+v %v", st, err)
	}

	// Not an organization's administrator, and not without a step-up.
	if _, err := s.svc.SetUp(octx, orgAdmin, keystore.ModePassphrase, []byte(setupPass)); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("an organization administrator set the keystore up: %v", err)
	}
	if _, err := s.svc.SetUp(ctx, admin, keystore.ModePassphrase, []byte(setupPass)); !errors.Is(err, httpapi.ErrStepUpRequired) {
		t.Fatalf("set up without a step-up: %v", err)
	}
	if got := s.audits(keystore.ActionSetUp); got != "denied:step_up_required" {
		t.Errorf("audit of the refused setup: %s", got)
	}
	s.step.set(admin.Actor.ID, true)

	for mode, pass := range map[string]string{"": setupPass, "auto": setupPass, keystore.ModePassphrase: "too short", keystore.ModeFile: setupPass} {
		if _, err := s.svc.SetUp(ctx, admin, mode, []byte(pass)); !errors.Is(err, apperr.ErrInvalid) {
			t.Errorf("mode %q with passphrase %q: %v", mode, pass, err)
		}
	}
	if kind, code, _ := kindOf(func() error { _, err := s.svc.SetUp(ctx, admin, keystore.ModeTPM, nil); return err }(), ""); kind != apperr.KindConflict || code != "keystore_refused" {
		t.Errorf("TPM protection on a host without a TPM: %v %s", kind, code)
	}

	res, err := s.svc.SetUp(ctx, admin, keystore.ModePassphrase, []byte(setupPass))
	if err != nil || res.Version != 1 || len(res.RecoveryCode) < 20 {
		t.Fatalf("set up: %+v %v", res, err)
	}
	if st, _ := s.svc.Platform(ctx, admin); st.State != keystore.StateUnsealed || st.Mode != keystore.ModePassphrase || st.RecoveryVerified || st.Primary != 0 {
		t.Fatalf("after setup: %+v", st)
	}
	// Set up once only.
	if kind, code, _ := kindOf(func() error { _, err := s.svc.SetUp(ctx, admin, keystore.ModeFile, nil); return err }(), ""); kind != apperr.KindConflict || code != "keystore_refused" {
		t.Errorf("a second setup: %v %s", kind, code)
	}

	// The bundle, to keep offline; not for an organization's administrator.
	if _, err := s.svc.RecoveryBundle(octx, orgAdmin, 1); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("an organization administrator downloaded the bundle: %v", err)
	}
	bundle, err := s.svc.RecoveryBundle(ctx, admin, 1)
	if err != nil || !bytes.Contains(bundle, []byte("easyrmm-kek-bundle-v1")) {
		t.Fatalf("bundle: %v", err)
	}
	if _, err := s.svc.RecoveryBundle(ctx, admin, 7); err == nil {
		t.Error("a bundle of a version the keystore does not have")
	}

	// A wrong code is said under the code's field; the right one proves it.
	other := strings.Repeat("0", len(res.RecoveryCode))
	if kind, _, msg := kindOf(func() error { _, err := s.svc.VerifyRecovery(ctx, admin, 1, []byte(other)); return err }(), "code"); kind != apperr.KindInvalid || msg == "" {
		t.Errorf("a wrong recovery code: %v %q", kind, msg)
	}
	if v, err := s.svc.VerifyRecovery(ctx, admin, 1, []byte(res.RecoveryCode)); err != nil || v != 1 {
		t.Fatalf("verify: %d %v", v, err)
	}
	st, _ = s.svc.Platform(ctx, admin)
	if !st.RecoveryVerified || st.Primary != 1 {
		t.Fatalf("after the proof: %+v", st)
	}
	// It wraps now, and is never started over.
	if kind, code, _ := kindOf(func() error { _, err := s.svc.StartOver(ctx, admin); return err }(), ""); kind != apperr.KindConflict || code != "keystore_refused" {
		t.Errorf("start over of a proved keystore: %v %s", kind, code)
	}
	// A new version, and its proof, from the console too.
	if v, err := s.svc.NewKEKVersion(ctx, admin); err != nil || v != 2 {
		t.Fatalf("new version: %d %v", v, err)
	}
	if v, err := s.svc.VerifyRecovery(ctx, admin, 2, []byte(res.RecoveryCode)); err != nil || v != 2 {
		t.Fatalf("verify the new version: %d %v", v, err)
	}
	if st, _ := s.svc.Platform(ctx, admin); st.Primary != 2 {
		t.Errorf("the new version is not primary: %+v", st)
	}

	for action, want := range map[string]string{
		keystore.ActionSetUp:          "denied:step_up_required,failure:refused,success:,failure:refused",
		keystore.ActionBundle:         "success:,failure:bad_request",
		keystore.ActionRecoveryVerify: "failure:denied,success:,success:",
		keystore.ActionStartOver:      "failure:refused",
		keystore.ActionNewVersion:     "success:",
	} {
		if got := s.audits(action); got != want {
			t.Errorf("audit of %s: %s, want %s", action, got, want)
		}
	}
	for what, secret := range map[string]string{"the passphrase": setupPass, "the recovery code": res.RecoveryCode} {
		if n := s.str(`SELECT count(*)::text FROM audit_log WHERE details::text LIKE '%' || $1 || '%'`, secret); n != "0" {
			t.Errorf("%s is in %s audit records", what, n)
		}
	}
}

// TestKeystoreFinishedWithoutTypingTheCode: once the bundle was downloaded the
// setup is finished on the administrator's word, with no code typed back;
// not before the download, not without a step-up, not by an organization's
// administrator. The code can still be checked afterwards.
func TestKeystoreFinishedWithoutTypingTheCode(t *testing.T) {
	s := newSetupFx(t, true)
	orgAdmin, octx := s.person("org-admin@example.com", rbac.RoleOrgAdmin)
	s.step.set(orgAdmin.Actor.ID, true)
	admin, ctx := s.super("root@example.com")
	res, err := s.svc.SetUp(ctx, admin, keystore.ModePassphrase, []byte(setupPass))
	if err != nil {
		t.Fatal(err)
	}
	st, _ := s.svc.Platform(ctx, admin)
	if len(st.Versions) != 1 || !st.Versions[0].CanConfirm || st.Versions[0].BundleTakenAt != nil {
		t.Fatalf("after setup: %+v", st.Versions)
	}
	if kind, code, _ := kindOf(func() error { _, err := s.svc.ConfirmRecovery(ctx, admin, 1); return err }(), ""); kind != apperr.KindConflict || code != "keystore_refused" {
		t.Fatalf("finished before the bundle was downloaded: %v %s", kind, code)
	}
	if _, err := s.svc.RecoveryBundle(ctx, admin, 1); err != nil {
		t.Fatal(err)
	}
	if _, err := s.svc.ConfirmRecovery(octx, orgAdmin, 1); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("an organization administrator finished the setup: %v", err)
	}
	s.step.set(admin.Actor.ID, false)
	if _, err := s.svc.ConfirmRecovery(ctx, admin, 1); !errors.Is(err, httpapi.ErrStepUpRequired) {
		t.Fatalf("finished without a step-up: %v", err)
	}
	s.step.set(admin.Actor.ID, true)
	if _, err := s.svc.ConfirmRecovery(ctx, admin, 0); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("no version named: %v", err)
	}
	if v, err := s.svc.ConfirmRecovery(ctx, admin, 1); err != nil || v != 1 {
		t.Fatalf("finish: %d %v", v, err)
	}
	st, _ = s.svc.Platform(ctx, admin)
	if !st.RecoveryVerified || st.Primary != 1 || st.Versions[0].Proof != keystore.ProofSelfCheck || st.Versions[0].BundleTakenAt == nil {
		t.Fatalf("after the finish: %+v", st)
	}
	// It wraps keys now.
	if kind, code, _ := kindOf(func() error { _, err := s.svc.StartOver(ctx, admin); return err }(), ""); kind != apperr.KindConflict || code != "keystore_refused" {
		t.Errorf("start over of a finished keystore: %v %s", kind, code)
	}
	// The code is checked later, when its administrator chooses to.
	if _, err := s.svc.VerifyRecovery(ctx, admin, 1, []byte(res.RecoveryCode)); err != nil {
		t.Fatal(err)
	}
	if st, _ := s.svc.Platform(ctx, admin); st.Versions[0].Proof != keystore.ProofCode {
		t.Errorf("after the code was checked: %+v", st.Versions[0])
	}
	if got := s.audits(keystore.ActionRecoveryConfirm); got != "failure:refused,denied:step_up_required,success:" {
		t.Errorf("audit: %s", got)
	}
}

// TestKeystoreUnsealFromTheConsole: a passphrase keystore that restarted is
// opened from the console; wrong passphrases are said under the field, and
// after too many the console is held back, the right passphrase included.
func TestKeystoreUnsealFromTheConsole(t *testing.T) {
	s := newSetupFx(t, true)
	admin, ctx := s.super("root@example.com")
	res, err := s.svc.SetUp(ctx, admin, keystore.ModePassphrase, []byte(setupPass))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.svc.VerifyRecovery(ctx, admin, 1, []byte(res.RecoveryCode)); err != nil {
		t.Fatal(err)
	}
	s.restart()
	if st, _ := s.svc.Platform(ctx, admin); st.State != keystore.StateSealed || st.Detail != "sealed: waiting for its passphrase" {
		t.Fatalf("after a restart: %+v", st)
	}
	s.step.set(admin.Actor.ID, false)
	if _, err := s.svc.Unseal(ctx, admin, []byte(setupPass)); !errors.Is(err, httpapi.ErrStepUpRequired) {
		t.Fatalf("unseal without a step-up: %v", err)
	}
	s.step.set(admin.Actor.ID, true)
	if _, err := s.svc.Unseal(ctx, admin, nil); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("an empty passphrase: %v", err)
	}
	if kind, _, msg := kindOf(func() error { _, err := s.svc.Unseal(ctx, admin, []byte("not the passphrase, not at all")); return err }(), "passphrase"); kind != apperr.KindInvalid || msg == "" {
		t.Errorf("a wrong passphrase: %v %q", kind, msg)
	}
	st, err := s.svc.Unseal(ctx, admin, []byte(setupPass))
	if err != nil || st.State != keystore.StateUnsealed || st.Primary != 1 {
		t.Fatalf("unseal: %+v %v", st, err)
	}
	if got := s.audits(keystore.ActionUnseal); got != "denied:step_up_required,failure:denied,success:" {
		t.Errorf("audit: %s", got)
	}

	s.restart()
	for range keystored.WrongAttempts {
		_, _ = s.svc.Unseal(ctx, admin, []byte("not the passphrase, not at all"))
	}
	if kind, code, _ := kindOf(func() error { _, err := s.svc.Unseal(ctx, admin, []byte(setupPass)); return err }(), ""); kind != apperr.KindTooMany || code != "keystore_attempts" {
		t.Errorf("the right passphrase after too many wrong ones: %v %s", kind, code)
	}
	if st, _ := s.svc.Platform(ctx, admin); st.State != keystore.StateSealed {
		t.Errorf("still sealed: %+v", st)
	}
}

// TestKeystoreStartOverFromTheConsole: a setup that was never finished (the
// recovery code was lost before it was proved) is started over, with another
// protection, from the console.
func TestKeystoreStartOverFromTheConsole(t *testing.T) {
	s := newSetupFx(t, true)
	admin, ctx := s.super("root@example.com")
	first, err := s.svc.SetUp(ctx, admin, keystore.ModePassphrase, []byte(setupPass))
	if err != nil {
		t.Fatal(err)
	}
	s.restart() // sealed, and nobody knows the passphrase any more
	st, err := s.svc.StartOver(ctx, admin)
	if err != nil || st.State != keystore.StateUninitialised || len(st.Versions) != 0 {
		t.Fatalf("start over: %+v %v", st, err)
	}
	second, err := s.svc.SetUp(ctx, admin, keystore.ModeFile, nil)
	if err != nil || second.RecoveryCode == first.RecoveryCode {
		t.Fatalf("set up again: %v", err)
	}
	if _, err := s.svc.VerifyRecovery(ctx, admin, 1, []byte(first.RecoveryCode)); err == nil {
		t.Error("the first keystore's code proved the second")
	}
	if _, err := s.svc.VerifyRecovery(ctx, admin, 1, []byte(second.RecoveryCode)); err != nil {
		t.Fatal(err)
	}
	s.restart()
	if st, _ := s.svc.Platform(ctx, admin); st.State != keystore.StateUnsealed || st.Mode != keystore.ModeFile || st.Primary != 1 {
		t.Errorf("the file-protected keystore after a restart: %+v", st)
	}
	if got := s.audits(keystore.ActionStartOver); got != "success:" {
		t.Errorf("audit: %s", got)
	}
}

// TestKeystoreConsoleSetupTurnedOff: with EASYRMM_KEYSTORE_CONSOLE_SETUP=off
// the keystore keeps every one of these at the host, and the console is told.
func TestKeystoreConsoleSetupTurnedOff(t *testing.T) {
	s := newSetupFx(t, false)
	admin, ctx := s.super("root@example.com")
	if st, err := s.svc.Platform(ctx, admin); err != nil || st.ConsoleSetup {
		t.Fatalf("status: %+v %v", st, err)
	}
	off := func(err error) bool {
		kind, code, _ := kindOf(err, "")
		return kind == apperr.KindConflict && code == "keystore_console_setup_off"
	}
	if _, err := s.svc.SetUp(ctx, admin, keystore.ModeFile, nil); !off(err) {
		t.Errorf("set up: %v", err)
	}
	if _, err := s.svc.Unseal(ctx, admin, []byte(setupPass)); !off(err) {
		t.Errorf("unseal: %v", err)
	}
	if _, err := s.svc.VerifyRecovery(ctx, admin, 1, []byte("code")); !off(err) {
		t.Errorf("verify: %v", err)
	}
	if _, err := s.svc.RecoveryBundle(ctx, admin, 1); !off(err) {
		t.Errorf("bundle: %v", err)
	}
	if _, err := s.svc.StartOver(ctx, admin); !off(err) {
		t.Errorf("start over: %v", err)
	}
	if _, err := s.svc.NewKEKVersion(ctx, admin); !off(err) {
		t.Errorf("new version: %v", err)
	}
	if _, err := s.svc.ConfirmRecovery(ctx, admin, 1); !off(err) {
		t.Errorf("finish: %v", err)
	}
	if st, _ := s.svc.Platform(ctx, admin); st.State != keystore.StateUninitialised {
		t.Errorf("a refused operation changed the keystore: %+v", st)
	}
}

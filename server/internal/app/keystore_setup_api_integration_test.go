//go:build integration

package app_test

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/config"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/keystored"
)

// newKeystore starts a keystore that was never set up, on a host without a
// TPM, on a real socket, and returns the socket's path. consoleSetup is
// EASYRMM_KEYSTORE_CONSOLE_SETUP.
func newKeystore(t *testing.T, consoleSetup bool) string {
	t.Helper()
	dir, err := os.MkdirTemp("", "ks-new")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	ks, err := keystored.Open(keystored.Options{Dir: filepath.Join(dir, "state"), HasTPM: func() bool { return false }})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(ks.Close)
	sock := filepath.Join(dir, "ks.sock")
	ln, err := keystored.Listen(sock, 0o660)
	if err != nil {
		t.Fatal(err)
	}
	uid := uint32(os.Getuid()) //nolint:gosec // a uid
	ctx, stop := context.WithCancel(context.Background())
	done := make(chan struct{})
	srv := &keystored.Server{KS: ks, ServiceUIDs: []uint32{uid}, AdminUID: uid, ConsoleSetup: consoleSetup}
	go func() { _ = srv.Serve(ctx, ln, nil); close(done) }()
	t.Cleanup(func() { stop(); <-done })
	return sock
}

type keystoreView struct {
	State            string `json:"state"`
	Mode             string `json:"mode"`
	Primary          int    `json:"primary"`
	RecoveryVerified bool   `json:"recoveryVerified"`
	TPMAvailable     bool   `json:"tpmAvailable"`
	ConsoleSetup     bool   `json:"consoleSetup"`
	Versions         []struct {
		Version    int    `json:"version"`
		State      string `json:"state"`
		Proof      string `json:"proof"`
		CanConfirm bool   `json:"canConfirm"`
	} `json:"versions"`
}

// TestKeystoreSetUpThroughTheAPI: a deployment whose keystore was never set
// up is taken to one that keeps recovery keys by the requests the console
// makes and nothing else: no command at the host, no file read there. Each
// needs a step-up, the code and the bundle come back uncached, a setup left
// before its proof is started over, and the audit log holds neither the
// passphrase nor the recovery code. The setup is finished with no code typed
// back, once the bundle was downloaded; the code is checked afterwards.
func TestKeystoreSetUpThroughTheAPI(t *testing.T) {
	const pass = "typed into the console, never at the host"
	sock := newKeystore(t, true)
	h := newHarnessWith(t, false, func(c *config.Config) { c.KeystoreSocket = sock })
	admin, adminTOTP := setUp(t, h)
	status := func() keystoreView {
		t.Helper()
		var st keystoreView
		admin.expect(http.StatusOK, "GET", "/api/v1/keystore", nil, &st)
		return st
	}
	if st := status(); st.State != "uninitialised" || !st.ConsoleSetup || st.TPMAvailable {
		t.Fatalf("a keystore that was never set up: %+v", st)
	}

	// Every one of these needs a second factor confirmed just now.
	for _, r := range []struct {
		method, path string
		body         any
	}{
		{"POST", "/api/v1/keystore/init", map[string]string{"mode": "passphrase", "passphrase": pass}},
		{"POST", "/api/v1/keystore/unseal", map[string]string{"passphrase": pass}},
		{"POST", "/api/v1/keystore/verify-recovery", map[string]any{"version": 1, "code": "0000"}},
		{"POST", "/api/v1/keystore/confirm-recovery", map[string]any{"version": 1}},
		{"GET", "/api/v1/keystore/recovery-file", nil},
		{"POST", "/api/v1/keystore/restore", map[string]any{"mode": "file", "code": "0000"}},
		{"GET", "/api/v1/keystore/bundles/1", nil},
		{"POST", "/api/v1/keystore/start-over", nil},
		{"POST", "/api/v1/keystore/versions", nil},
		{"POST", "/api/v1/keystore/versions/1/destroy", map[string]string{"code": "0000"}},
		{"POST", "/api/v1/keystore/change-protection", map[string]string{"mode": "file", "current": pass}},
		{"POST", "/api/v1/keystore/escrow-check", nil},
		{"POST", "/api/v1/keystore/escrow-check/escrow-again", map[string]any{}},
	} {
		wantStatus(t, admin.do(r.method, r.path, r.body), http.StatusUnauthorized, "step_up_required")
	}
	admin.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, adminTOTP, time.Now().Add(30*time.Second))}, nil)

	// The setup form's suggested passphrase; restoring lost versions needs a code and a recovery file; a retired
	// escrow key is named by its id, and one nobody has is refused.
	var suggested struct {
		Passphrase string `json:"passphrase"`
	}
	admin.expect(http.StatusOK, "POST", "/api/v1/keystore/passphrase", nil, &suggested)
	if suggested.Passphrase == "" {
		t.Fatal("no passphrase suggested")
	}
	wantStatus(t, admin.do("POST", "/api/v1/keystore/restore-lost", map[string]string{"code": "", "file": ""}), http.StatusUnprocessableEntity, "validation_failed")
	somewhere := "/api/v1/organizations/00000000-0000-4000-8000-0000000000aa/keystore/retired-keys/"
	wantStatus(t, admin.do("POST", somewhere+"not-a-key/destroy", nil), http.StatusNotFound, "not_found")
	if r := admin.do("POST", somewhere+"00000000-0000-4000-8000-0000000000bb/destroy", nil); r.status < 400 || r.status >= 500 {
		t.Fatalf("destroying a retired key nobody has: %d", r.status)
	}

	wantStatus(t, admin.do("POST", "/api/v1/keystore/init", map[string]string{"mode": "passphrase", "passphrase": "too short"}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", "/api/v1/keystore/init", map[string]string{"mode": "", "passphrase": pass}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", "/api/v1/keystore/init", map[string]string{"mode": "tpm"}), http.StatusConflict, "keystore_refused")

	// A first setup, left before its proof and with its code lost: started over.
	var lost struct {
		RecoveryCode string `json:"recoveryCode"`
	}
	admin.expect(http.StatusOK, "POST", "/api/v1/keystore/init", map[string]string{"mode": "passphrase", "passphrase": pass}, &lost)
	if st := status(); st.State != "unsealed" || st.RecoveryVerified || len(st.Versions) != 1 || st.Versions[0].State != "pending" {
		t.Fatalf("after a setup that was not proved: %+v", st)
	}
	var over keystoreView
	admin.expect(http.StatusOK, "POST", "/api/v1/keystore/start-over", nil, &over)
	if over.State != "uninitialised" || len(over.Versions) != 0 {
		t.Fatalf("after starting over: %+v", over)
	}

	// The setup that stays: the code once, uncached; the bundle as a file.
	var made struct {
		RecoveryCode string `json:"recoveryCode"`
		Version      int    `json:"version"`
	}
	r := admin.expect(http.StatusOK, "POST", "/api/v1/keystore/init", map[string]string{"mode": "passphrase", "passphrase": pass}, &made)
	if made.Version != 1 || len(made.RecoveryCode) < 20 || made.RecoveryCode == lost.RecoveryCode || r.header.Get("Cache-Control") != "no-store" {
		t.Fatalf("setup: version %d, cache %q", made.Version, r.header.Get("Cache-Control"))
	}
	// Not finished before the bundle has been downloaded.
	if st := status(); !st.Versions[0].CanConfirm {
		t.Fatalf("a new setup cannot be finished without the code: %+v", st)
	}
	wantStatus(t, admin.do("POST", "/api/v1/keystore/confirm-recovery", map[string]any{"version": 1}), http.StatusConflict, "keystore_refused")
	b := admin.do("GET", "/api/v1/keystore/bundles/1", nil)
	if b.status != http.StatusOK || !bytes.Contains(b.body, []byte("easyrmm-kek-bundle-v1")) ||
		b.header.Get("Content-Disposition") != `attachment; filename="easyrmm-keystore-kek-v1.bundle"` ||
		b.header.Get("Cache-Control") != "no-store" || b.header.Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("bundle: %d %v", b.status, b.header)
	}
	wantStatus(t, admin.do("GET", "/api/v1/keystore/bundles/0", nil), http.StatusNotFound, "not_found")
	wantStatus(t, admin.do("GET", "/api/v1/keystore/bundles/..%2Fstate.json", nil), http.StatusNotFound, "not_found")

	// Finished, with no code typed back.
	admin.expect(http.StatusOK, "POST", "/api/v1/keystore/confirm-recovery", map[string]any{"version": 1}, nil)
	if st := status(); st.State != "unsealed" || st.Mode != "passphrase" || !st.RecoveryVerified || st.Primary != 1 || st.Versions[0].Proof != "self_check" {
		t.Fatalf("after the finish: %+v", st)
	}
	// The code is checked when its administrator chooses to: the first keystore's proves nothing of this one; its own does.
	wantStatus(t, admin.do("POST", "/api/v1/keystore/verify-recovery", map[string]any{"version": 1, "code": lost.RecoveryCode}), http.StatusUnprocessableEntity, "validation_failed")
	admin.expect(http.StatusOK, "POST", "/api/v1/keystore/verify-recovery", map[string]any{"version": 1, "code": made.RecoveryCode}, nil)
	if st := status(); !st.RecoveryVerified || st.Primary != 1 || st.Versions[0].Proof != "code" {
		t.Fatalf("after the code was checked: %+v", st)
	}
	wantStatus(t, admin.do("POST", "/api/v1/keystore/start-over", nil), http.StatusConflict, "keystore_refused")
	wantStatus(t, admin.do("POST", "/api/v1/keystore/unseal", map[string]string{"passphrase": pass}), http.StatusConflict, "keystore_refused")
	// The recovery file: every version's bundle and the salt, never the code,
	// never cached. An open keystore is not restored over, and what is sent
	// as a recovery file has to be one.
	rf := admin.do("GET", "/api/v1/keystore/recovery-file", nil)
	var doc struct {
		Format       string            `json:"format"`
		RecoverySalt string            `json:"recoverySalt"`
		Bundles      []json.RawMessage `json:"bundles"`
	}
	rf.decode(t, &doc)
	if rf.status != http.StatusOK || doc.Format != "easyrmm-keystore-recovery-file-v1" || doc.RecoverySalt == "" || len(doc.Bundles) != 1 ||
		bytes.Contains(rf.body, []byte(made.RecoveryCode)) || rf.header.Get("Cache-Control") != "no-store" {
		t.Fatalf("recovery file: %d %s", rf.status, rf.body)
	}
	wantStatus(t, admin.do("POST", "/api/v1/keystore/restore", map[string]any{"mode": "file", "code": made.RecoveryCode, "file": json.RawMessage(rf.body)}), http.StatusConflict, "keystore_refused")
	wantStatus(t, admin.do("POST", "/api/v1/keystore/restore", map[string]any{"mode": "file", "code": made.RecoveryCode, "file": map[string]string{"format": "a-photo"}}), http.StatusUnprocessableEntity, "validation_failed")
	// The protection is changed with no restore: the current passphrase is
	// asked for, a wrong one is the field's problem, and the keystore stays open.
	const pass2 = "a second passphrase, typed into the console"
	wantStatus(t, admin.do("POST", "/api/v1/keystore/change-protection", map[string]string{"mode": "passphrase", "passphrase": pass2, "current": "not the passphrase at all"}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", "/api/v1/keystore/change-protection", map[string]string{"mode": "passphrase", "passphrase": "short", "current": pass}), http.StatusUnprocessableEntity, "validation_failed")
	cp := admin.expect(http.StatusOK, "POST", "/api/v1/keystore/change-protection", map[string]string{"mode": "passphrase", "passphrase": pass2, "current": pass}, nil)
	if cp.header.Get("Cache-Control") != "no-store" {
		t.Errorf("change-protection is cached: %v", cp.header)
	}
	if st := status(); st.State != "unsealed" || st.Mode != "passphrase" || !st.RecoveryVerified {
		t.Fatalf("after the protection changed: %+v", st)
	}
	// Checking the escrow again: no record yet, so a run that finishes at once.
	var rep struct {
		Run     *struct{ Reason string } `json:"run"`
		Devices []json.RawMessage        `json:"devices"`
	}
	cr := admin.expect(http.StatusOK, "GET", "/api/v1/keystore/escrow-check", nil, &rep)
	if rep.Run != nil || rep.Devices == nil || cr.header.Get("Cache-Control") != "no-store" {
		t.Fatalf("before a re-check: %s", cr.body)
	}
	admin.expect(http.StatusAccepted, "POST", "/api/v1/keystore/escrow-check", nil, nil)
	admin.expect(http.StatusOK, "GET", "/api/v1/keystore/escrow-check", nil, &rep)
	if rep.Run == nil || rep.Run.Reason != "requested" {
		t.Fatalf("after a re-check: %+v", rep)
	}
	admin.expect(http.StatusAccepted, "POST", "/api/v1/keystore/escrow-check/escrow-again", map[string]any{}, nil)
	admin.expect(http.StatusCreated, "POST", "/api/v1/keystore/versions", nil, nil)
	if st := status(); len(st.Versions) != 2 || st.Primary != 1 {
		t.Fatalf("after a new version: %+v", st)
	}
	// An old version is destroyed only when a newer one is in use: here the
	// first is the one in use, and the number is not one the keystore has.
	wantStatus(t, admin.do("POST", "/api/v1/keystore/versions/1/destroy", map[string]string{"code": "0000"}), http.StatusConflict, "keystore_version_not_old")
	wantStatus(t, admin.do("POST", "/api/v1/keystore/versions/x/destroy", map[string]string{"code": "0000"}), http.StatusNotFound, "not_found")
	wantStatus(t, admin.do("POST", "/api/v1/keystore/versions/1/destroy", map[string]string{"code": ""}), http.StatusUnprocessableEntity, "validation_failed")

	// The record of it all, and nothing secret in it.
	var actions, withSecret string
	if err := h.db.DB.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		if err := tx.QueryRow(context.Background(), `SELECT coalesce(string_agg(action || '=' || outcome, ' ' ORDER BY id), '') FROM audit_log
			WHERE action LIKE 'keystore.%' AND outcome <> 'denied'`).Scan(&actions); err != nil {
			return err
		}
		return tx.QueryRow(context.Background(), `SELECT count(*)::text FROM audit_log WHERE details::text LIKE '%' || $1 || '%' OR details::text LIKE '%' || $2 || '%'
			OR details::text LIKE '%' || $3 || '%' OR details::text LIKE '%' || $4 || '%'`, pass, made.RecoveryCode, lost.RecoveryCode, pass2).Scan(&withSecret)
	}); err != nil {
		t.Fatal(err)
	}
	want := strings.Join([]string{
		"keystore.set_up=failure", "keystore.set_up=success", "keystore.start_over=success", "keystore.set_up=success",
		"keystore.recovery_confirm=failure", "keystore.bundle_download=success", "keystore.recovery_confirm=success",
		"keystore.recovery_verify=failure", "keystore.recovery_verify=success",
		"keystore.start_over=failure", "keystore.unseal=failure", "keystore.recovery_file_download=success", "keystore.restore=failure",
		"keystore.change_protection=failure", "keystore.change_protection=success",
		"keystore.recheck_started=success",
		"keystore.new_version=success",
	}, " ")
	if actions != want {
		t.Errorf("audit:\n got %s\nwant %s", actions, want)
	}
	if withSecret != "0" {
		t.Errorf("%s audit records hold the passphrase or a recovery code", withSecret)
	}
}

// TestKeystoreSetUpKeptAtTheHost: with console setup turned off the API
// refuses each of these, stepped up or not, and says where it is done.
func TestKeystoreSetUpKeptAtTheHost(t *testing.T) {
	sock := newKeystore(t, false)
	h := newHarnessWith(t, false, func(c *config.Config) { c.KeystoreSocket = sock })
	admin, adminTOTP := setUp(t, h)
	admin.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, adminTOTP, time.Now().Add(30*time.Second))}, nil)
	var st keystoreView
	admin.expect(http.StatusOK, "GET", "/api/v1/keystore", nil, &st)
	if st.State != "uninitialised" || st.ConsoleSetup {
		t.Fatalf("status: %+v", st)
	}
	r := admin.do("POST", "/api/v1/keystore/init", map[string]string{"mode": "file"})
	wantStatus(t, r, http.StatusConflict, "keystore_console_setup_off")
	if !bytes.Contains(r.body, []byte("at the host")) {
		t.Errorf("the refusal does not say where the keystore is set up: %s", r.body)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/keystore", nil, &st)
	if st.State != "uninitialised" {
		t.Errorf("a refused setup changed the keystore: %+v", st)
	}
}

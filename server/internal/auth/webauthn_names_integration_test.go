//go:build integration

package auth_test

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/auth/webauthntest"
)

// Passkeys across a move to a new name (ADR-0061, slice 7): keys under the old
// relying party ID keep working at the new name through the related origins
// document, new keys are registered under the new ID, the old name stops being
// an origin once it redirects, and step 4 waits for people whose only second
// factor is an old key that has not worked at the new name.
func TestKeysSurviveAMoveToANewName(t *testing.T) {
	ctx := context.Background()
	e := newEnv(t, nil)
	const newID, newOrigin = "rmm.example.net", "https://rmm.example.net"

	// A person whose only second factor is a key under the old name.
	userID, oldKey, _ := e.keyUser(t, "key@example.com")
	_, onlyOld, _ := e.keyUser(t, "old@example.com")
	if blockers, err := e.svc.OnlyKeysFromTheOldName(ctx, newOrigin); err != nil || len(blockers) != 2 || blockers[0] != "key@example.com" {
		t.Fatalf("step 4 waits for: %v %v", blockers, err)
	}

	// The deployment moves: the new name is the primary and the old one is
	// still served.
	names := auth.WebAuthnNames{Primary: newOrigin, Origins: []string{newOrigin, origin}}
	e.svc.SetWebAuthnNames(func() auth.WebAuthnNames { return names })
	if st := e.svc.WebAuthn(); !st.Available || st.Origin != newOrigin {
		t.Fatalf("status after the move: %+v", st)
	}

	// The sign-in page offers the old name's passkeys by their own button.
	if names := e.svc.LegacyPasskeyNames(ctx); len(names) != 1 || names[0] != rpID {
		t.Errorf("passkey names of earlier consoles: %v, want [%s]", names, rpID)
	}

	// The old key is asked for under its own ID, and works from the new name
	// (the browser read the old name's related origins document).
	oldKey.Origin = newOrigin
	tok, err := e.mfa(t, "key@example.com", oldKey)
	if err != nil || tok == "" {
		t.Fatalf("an old key at the new name: %v", err)
	}
	keys, _ := e.svc.SecurityKeys(ctx, userID)
	if len(keys) != 1 || keys[0].RPID != rpID || keys[0].LastUsedOrigin != newOrigin {
		t.Fatalf("the key after use: %+v", keys)
	}
	// It has now worked at the new name: step 4 no longer waits for it.
	if blockers, _ := e.svc.OnlyKeysFromTheOldName(ctx, newOrigin); len(blockers) != 1 || blockers[0] != "old@example.com" {
		t.Errorf("step 4 waits for: %v, want only the person whose key has not worked yet", blockers)
	}

	// The old name serves the list of origins while keys are registered under
	// it, and nothing for a name no key was registered under.
	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "https://"+rpID+"/.well-known/webauthn", nil)
	e.svc.ServeRelatedOrigins(rec, req)
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), newOrigin) {
		t.Errorf("related origins at the old name: %d %s", rec.Code, rec.Body.String())
	}
	rec = httptest.NewRecorder()
	e.svc.ServeRelatedOrigins(rec, httptest.NewRequest(http.MethodGet, "https://"+newID+"/.well-known/webauthn", nil))
	if rec.Code != http.StatusNotFound {
		t.Errorf("related origins at a name without keys: %d", rec.Code)
	}

	// A new key is registered at the new name, under the new ID.
	newKey := webauthntest.New(t, newID, newOrigin)
	if _, err := e.register(t, tok, goodPassword, "New key", newKey); err != nil {
		t.Fatalf("registering at the new name: %v", err)
	}
	keys, _ = e.svc.SecurityKeys(ctx, userID)
	if len(keys) != 2 || keys[1].RPID != newID {
		t.Fatalf("keys: %+v", keys)
	}
	// The second-factor step asks for the new ID's keys first.
	newTok, err := e.mfa(t, "key@example.com", newKey)
	if err != nil || newTok == "" {
		t.Fatalf("the new key at the new name: %v", err)
	}

	// Step 4: the old name redirects, so an assertion made at it is refused,
	// the old key's included; the old key still works at the primary. (This
	// person has only an old key, so it is the one asked for.)
	names.Narrowed = true
	if _, err := e.mfa(t, "old@example.com", onlyOld); err == nil {
		t.Error("a key was accepted at the old name after it began redirecting")
	}
	onlyOld.Origin = newOrigin
	if _, err := e.mfa(t, "old@example.com", onlyOld); err != nil {
		t.Errorf("an old key at the primary after step 4: %v", err)
	}
	if _, err := e.mfa(t, "key@example.com", newKey); err != nil {
		t.Errorf("the new key after step 4: %v", err)
	}
}

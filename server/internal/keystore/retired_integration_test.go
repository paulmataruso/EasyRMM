//go:build integration

package keystore_test

import (
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// ADR-0081 section 10: a retired escrow key is destroyed only when no record
// needs it and its retention has passed; the console does it, with a step-up
// and an audit row, and the active key is never destroyed.
func TestDestroyRetiredOrgKey(t *testing.T) {
	r := readFx(t)
	admin, actx := r.person("admin@example.com", rbac.RoleOrgAdmin)
	tech, tctx := r.person("tech@example.com", rbac.RoleTechnician)
	adminID := actx.Value(ctxUser{}).(uuid.UUID)
	r.step.set(adminID, true)
	oldKey := uuid.MustParse(r.str(`SELECT id::text FROM keystore_org_keys WHERE state = 'active'`))
	activeBefore := oldKey
	if err := r.svc.RotateOrgKey(actx, admin, r.acme); err != nil {
		t.Fatal(err)
	}
	newKey := uuid.MustParse(r.str(`SELECT id::text FROM keystore_org_keys WHERE state = 'active'`))
	conflict := func(err error, code string) {
		t.Helper()
		if kind, got, _ := kindOf(err, ""); kind != apperr.KindConflict || got != code {
			t.Fatalf("got %v (%s), want conflict %s", err, got, code)
		}
	}
	// The active key is never destroyed.
	conflict(r.svc.DestroyRetiredKey(actx, admin, r.acme, newKey), "keystore_key_not_retired")
	// Records may still be sealed to the old key: refused, whatever the clock says.
	r.svc.SetClock(func() time.Time { return time.Now().Add(keystore.DestroyRetention + time.Hour) })
	r.exec(`UPDATE keystore_org_keys SET drained_at = NULL WHERE id = $1`, oldKey)
	if n := r.str(`SELECT count(*)::text FROM recovery_key_escrows WHERE org_key_id = $1 AND state IN ('verified','conflict','pending','stale')`, oldKey); n != "1" && n != "0" {
		t.Fatalf("records on the old key: %s", n)
	}
	for range 50 {
		if _, err := r.svc.ResealRecords(r.ctx); err != nil {
			t.Fatal(err)
		}
		if r.str(`SELECT (drained_at IS NOT NULL)::text FROM keystore_org_keys WHERE id = $1`, oldKey) == "true" {
			break
		}
	}
	r.svc.SetClock(time.Now)
	// Drained, but inside the retention.
	info, err := r.svc.SettingsOf(actx, admin, r.acme)
	if err != nil || info.Key == nil || len(info.Key.RetiredKeys) != 1 || info.Key.RetiredKeys[0].Destroyable || info.Key.RetiredKeys[0].DestroyableAfter == nil {
		t.Fatalf("settings: %+v %v", info.Key, err)
	}
	conflict(r.svc.DestroyRetiredKey(actx, admin, r.acme, oldKey), "keystore_key_retained")
	// A record that still needs the key keeps it.
	r.svc.SetClock(func() time.Time { return time.Now().Add(keystore.DestroyRetention + time.Hour) })
	r.exec(`UPDATE recovery_key_escrows SET org_key_id = $1 WHERE org_key_id = $2`, oldKey, newKey)
	conflict(r.svc.DestroyRetiredKey(actx, admin, r.acme, oldKey), "keystore_key_in_use")
	r.exec(`UPDATE recovery_key_escrows SET org_key_id = $2 WHERE org_key_id = $1`, oldKey, newKey)

	// Permission, scope and step-up.
	if err := r.svc.DestroyRetiredKey(tctx, tech, r.acme, oldKey); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("a technician destroyed a key: %v", err)
	}
	restore := devscope.Set(r.globex)
	err = r.svc.DestroyRetiredKey(actx, admin, r.acme, oldKey)
	restore()
	if !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("outside the dev scope: %v", err)
	}
	r.step.set(adminID, false)
	if err := r.svc.DestroyRetiredKey(actx, admin, r.acme, oldKey); !errors.Is(err, httpapi.ErrStepUpRequired) {
		t.Fatalf("no step-up: %v", err)
	}
	r.step.set(adminID, true)
	// Another organization's key is not found.
	if err := r.svc.DestroyRetiredKey(actx, admin, r.globex, oldKey); err == nil {
		t.Fatal("a key was destroyed through another organization")
	}

	info, _ = r.svc.SettingsOf(actx, admin, r.acme)
	if len(info.Key.RetiredKeys) != 1 || !info.Key.RetiredKeys[0].Destroyable {
		t.Fatalf("destroyable: %+v", info.Key.RetiredKeys)
	}
	if err := r.svc.DestroyRetiredKey(actx, admin, r.acme, oldKey); err != nil {
		t.Fatal(err)
	}
	if got := r.str(`SELECT state || ':' || wrapped_private FROM keystore_org_keys WHERE id = $1`, oldKey); got != "destroyed:ks1.destroyed" {
		t.Fatalf("the destroyed key: %s", got)
	}
	if got := r.str(`SELECT count(*)::text FROM recovery_key_escrows WHERE org_key_id = $1 AND state NOT IN ('destroyed')`, oldKey); got != "0" {
		t.Fatalf("records left on the destroyed key: %s", got)
	}
	if got := r.str(`SELECT count(*)::text FROM audit_log WHERE action = $1`, keystore.ActionOrgKeyDestroyed); got != "1" {
		t.Fatalf("audit rows: %s", got)
	}
	// Nothing re-wraps or reconciles a destroyed key, and the active one still reads.
	if n, err := r.svc.ReconcileKEK(r.ctx); err != nil || n != 0 {
		t.Fatalf("reconcile: %d %v", n, err)
	}
	if got := r.str(`SELECT id::text FROM keystore_org_keys WHERE state = 'active'`); got != newKey.String() || activeBefore == newKey {
		t.Fatalf("active key: %s", got)
	}
	conflict(r.svc.DestroyRetiredKey(actx, admin, r.acme, oldKey), "keystore_key_not_retired")
	c, ctx := r.person("reader@example.com", rbac.RoleTechnician, rbac.RoleKeyReader)
	r.step.set(ctx.Value(ctxUser{}).(uuid.UUID), true)
	res, err := r.read(c, ctx, goodReason)
	if err != nil || string(res.Key) != password1 {
		t.Fatalf("read after the destruction: %v", err)
	}
	res.Wipe()
}

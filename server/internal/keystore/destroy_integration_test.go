//go:build integration

package keystore_test

import (
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// ADR-0081 section 10: an old KEK version is destroyed only when no key is
// wrapped by it, after the retention, with the recovery code, a step-up and an
// audit row; and never one that is in use.
func TestDestroyOldKEKVersion(t *testing.T) {
	s := newSetupFx(t, true)
	admin, ctx := s.super("root@example.com")
	res, err := s.svc.SetUp(ctx, admin, keystore.ModePassphrase, []byte(setupPass))
	if err != nil {
		t.Fatal(err)
	}
	code := func() []byte { return []byte(res.RecoveryCode) }
	if _, err := s.svc.VerifyRecovery(ctx, admin, 1, code()); err != nil {
		t.Fatal(err)
	}
	// Version 1 wraps a key (an escrow key of the organization).
	s.exec(`INSERT INTO keystore_org_keys (organization_id, purpose, version, public_key, wrapped_private, kek_version)
		VALUES ($1, 'service', 1, NULL, 'ks1.1.AAAA', 1)`, s.acme)
	if _, err := s.svc.NewKEKVersion(ctx, admin); err != nil {
		t.Fatal(err)
	}
	if _, err := s.svc.VerifyRecovery(ctx, admin, 2, code()); err != nil {
		t.Fatal(err)
	}
	refusedWith := func(want string) {
		t.Helper()
		_, err := s.svc.DestroyKEKVersion(ctx, admin, 1, code())
		if kind, got, _ := kindOf(err, ""); kind != apperr.KindConflict || got != want {
			t.Fatalf("destroy: %v %s, want %s", kind, got, want)
		}
	}
	refusedWith("keystore_version_in_use")
	s.exec(`UPDATE keystore_org_keys SET kek_version = 2`)
	refusedWith("keystore_version_retained")
	if _, err := s.svc.DestroyKEKVersion(ctx, admin, 2, code()); err == nil {
		t.Fatal("the version in use was destroyed")
	}

	// The retention passed.
	s.svc.SetClock(func() time.Time { return time.Now().Add(keystore.DestroyRetention + time.Hour) })
	st, _ := s.svc.Platform(ctx, admin)
	if len(st.KEKRetention) != 1 || !st.KEKRetention[0].Destroyable || st.KEKRetention[0].Version != 1 {
		t.Fatalf("retention: %+v", st.KEKRetention)
	}
	// Not an organization's administrator, not without a step-up, not with a wrong code.
	orgAdmin, octx := s.person("org@example.com", rbac.RoleOrgAdmin)
	if _, err := s.svc.DestroyKEKVersion(octx, orgAdmin, 1, code()); err == nil {
		t.Fatal("an organization administrator destroyed a key version")
	}
	s.step.set(admin.Actor.ID, false)
	if _, err := s.svc.DestroyKEKVersion(ctx, admin, 1, code()); err == nil {
		t.Fatal("destroyed without a step-up")
	}
	s.step.set(admin.Actor.ID, true)
	if _, err := s.svc.DestroyKEKVersion(ctx, admin, 1, []byte(strings.Repeat("0", len(res.RecoveryCode)))); err == nil {
		t.Fatal("destroyed with a wrong recovery code")
	}
	if v, err := s.svc.DestroyKEKVersion(ctx, admin, 1, code()); err != nil || v != 1 {
		t.Fatalf("destroy: %d %v", v, err)
	}
	st, _ = s.svc.Platform(ctx, admin)
	if len(st.Versions) != 1 || len(st.Destroyed) != 1 || st.Destroyed[0].Version != 1 || len(st.KEKRetention) != 0 {
		t.Fatalf("after: %+v", st)
	}
	if got := s.audits(keystore.ActionDestroyVersion); got != "denied:step_up_required,failure:denied,success:" {
		t.Errorf("audit: %s", got)
	}
	if n := s.str(`SELECT count(*)::text FROM audit_log WHERE details::text LIKE '%' || $1 || '%'`, res.RecoveryCode); n != "0" {
		t.Errorf("the recovery code is in %s audit records", n)
	}
	// A key wrapped by the destroyed version cannot be opened any more.
	if _, err := s.svc.DestroyKEKVersion(ctx, admin, 1, code()); err == nil {
		t.Error("a destroyed version was destroyed again")
	}
}

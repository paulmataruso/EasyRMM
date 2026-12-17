//go:build integration

package agentprotection

import (
	"context"
	"crypto/subtle"
	"encoding/base64"
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type fix struct {
	t    *testing.T
	ctx  context.Context
	db   *database.DB
	svc  *Service
	sys  access.Caller
	org  uuid.UUID
}

func newFix(t *testing.T) *fix {
	t.Helper()
	inst := testdb.New(t)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: []byte(strings.Repeat("k", 32))})
	if err != nil {
		t.Fatal(err)
	}
	f := &fix{t: t, ctx: context.Background(), db: inst.DB, sys: access.System("test")}
	f.svc = New(inst.DB, audit.New(inst.DB, nil), sealer)
	f.org = f.insert(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	return f
}

func (f *fix) insert(sql string, args ...any) (id uuid.UUID) {
	f.t.Helper()
	err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) })
	if err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fix) count(sql string, args ...any) (n int) {
	f.t.Helper()
	err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&n) })
	if err != nil {
		f.t.Fatal(err)
	}
	return n
}

func (f *fix) as(role rbac.Role, org uuid.UUID) access.Caller {
	f.t.Helper()
	id := f.insert(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, uuid.NewString()+"@example.com")
	a := rbac.Assignment{Role: role, OrganizationID: org}
	p, err := rbac.NewPrincipal(id, []rbac.Assignment{a})
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: "u"})
}

func TestSettingsLifecycle(t *testing.T) {
	f := newFix(t)
	admin := f.as(rbac.RoleOrgAdmin, f.org)

	got, err := f.svc.Get(f.ctx, admin, f.org)
	if err != nil || got.Enabled || got.PasswordSet {
		t.Fatalf("fresh: %+v %v", got, err)
	}
	if _, err := f.svc.SetEnabled(f.ctx, admin, f.org, true); err == nil {
		t.Fatal("switched on without a password")
	}
	if p, err := f.svc.Policy(f.ctx, f.org); err != nil || p != nil {
		t.Fatalf("policy while off: %+v %v", p, err)
	}

	if _, err := f.svc.SetPassword(f.ctx, admin, f.org, "short"); err == nil {
		t.Fatal("short password accepted")
	}
	got, err = f.svc.SetPassword(f.ctx, admin, f.org, "correct horse battery")
	if err != nil || !got.PasswordSet || got.PasswordUpdatedAt == nil || got.Enabled {
		t.Fatalf("set: %+v %v", got, err)
	}
	if got, err = f.svc.SetEnabled(f.ctx, admin, f.org, true); err != nil || !got.Enabled {
		t.Fatalf("enable: %+v %v", got, err)
	}

	// The plaintext is stored sealed, and only the verifier goes to the agent.
	var ct []byte
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT uninstall_password_ct FROM agent_protection_settings WHERE organization_id = $1`, f.org).Scan(&ct)
	})
	if len(ct) == 0 || strings.Contains(string(ct), "correct horse") {
		t.Fatalf("stored password %q", ct)
	}
	p, err := f.svc.Policy(f.ctx, f.org)
	if err != nil || p == nil || !p.Enabled || p.Params != agentproto.TamperParams {
		t.Fatalf("policy: %+v %v", p, err)
	}
	hash, _ := base64.StdEncoding.DecodeString(p.UninstallHash)
	salt, _ := base64.StdEncoding.DecodeString(p.Salt)
	if subtle.ConstantTimeCompare(hash, Derive("correct horse battery", salt)) != 1 {
		t.Error("the verifier does not match the password")
	}
	if subtle.ConstantTimeCompare(hash, Derive("wrong", salt)) == 1 {
		t.Error("the verifier matches a wrong password")
	}

	// Revealing gives the password back and is audited; rotating changes the salt and the verifier.
	if pw, err := f.svc.RevealPassword(f.ctx, admin, f.org); err != nil || pw != "correct horse battery" {
		t.Fatalf("reveal: %q %v", pw, err)
	}
	if _, err := f.svc.SetPassword(f.ctx, admin, f.org, "another long secret"); err != nil {
		t.Fatal(err)
	}
	p2, _ := f.svc.Policy(f.ctx, f.org)
	if p2.Salt == p.Salt || p2.UninstallHash == p.UninstallHash {
		t.Error("rotating kept the salt or the verifier")
	}
	if pw, _ := f.svc.RevealPassword(f.ctx, admin, f.org); pw != "another long secret" {
		t.Errorf("revealed %q after rotating", pw)
	}

	// Off again: no policy.
	if _, err := f.svc.SetEnabled(f.ctx, admin, f.org, false); err != nil {
		t.Fatal(err)
	}
	if p, _ := f.svc.Policy(f.ctx, f.org); p != nil {
		t.Errorf("policy while off: %+v", p)
	}

	for action, want := range map[string]int{ActionPasswordSet: 2, ActionPasswordReveal: 2, ActionUpdated: 2} {
		if n := f.count(`SELECT count(*) FROM audit_log WHERE action = $1 AND organization_id = $2`, action, f.org); n != want {
			t.Errorf("%s audited %d times, want %d", action, n, want)
		}
	}
	// No audit row ever carries a password.
	if n := f.count(`SELECT count(*) FROM audit_log WHERE details::text LIKE '%horse%' OR details::text LIKE '%secret%'`); n != 0 {
		t.Errorf("%d audit rows hold a password", n)
	}
}

func TestSettingsAuthorization(t *testing.T) {
	f := newFix(t)
	otherOrg := f.insert(`INSERT INTO organizations (name) VALUES ('Other') RETURNING id`)
	tech := f.as(rbac.RoleTechnician, f.org)
	foreign := f.as(rbac.RoleOrgAdmin, otherOrg)

	for name, c := range map[string]access.Caller{"technician": tech, "another organization's admin": foreign} {
		if _, err := f.svc.Get(f.ctx, c, f.org); !errors.Is(err, apperr.ErrForbidden) {
			t.Errorf("%s get: %v", name, err)
		}
		if _, err := f.svc.SetEnabled(f.ctx, c, f.org, false); !errors.Is(err, apperr.ErrForbidden) {
			t.Errorf("%s set: %v", name, err)
		}
		if _, err := f.svc.SetPassword(f.ctx, c, f.org, "long enough password"); !errors.Is(err, apperr.ErrForbidden) {
			t.Errorf("%s password: %v", name, err)
		}
		if _, err := f.svc.RevealPassword(f.ctx, c, f.org); !errors.Is(err, apperr.ErrForbidden) {
			t.Errorf("%s reveal: %v", name, err)
		}
	}
	// An unknown organization is not found; revealing before any password is too.
	if _, err := f.svc.Get(f.ctx, f.sys, uuid.New()); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("unknown organization: %v", err)
	}
	if _, err := f.svc.RevealPassword(f.ctx, f.sys, f.org); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("reveal without a password: %v", err)
	}
}

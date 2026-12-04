//go:build integration

package rdpcreds_test

import (
	"context"
	"crypto/rand"
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/rdpcreds"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
)

func shared(pw string) rdpcreds.SaveInput {
	in := save(pw)
	in.Scope = rdpcreds.ScopeDevice
	in.Label = "Shared local admin"
	return in
}

// TestSharedLevel: the device's shared credential (ADR-0079 slice 4) is off
// until an organization administrator turns it on, is managed by site
// administrators and above, is used without being seen by anyone who may use
// it, and stops working the moment the switch goes off.
func TestSharedLevel(t *testing.T) {
	f := newFx(t)
	boss, _ := f.user("boss@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	siteAdmin, _ := f.user("site@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme})
	tech, techID := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	viewer, viewerID := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	outsider, _ := f.user("out@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.globex})
	super, _ := f.user("root@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	dev := f.device(f.acme, f.hq, "srv1", "windows")
	linux := f.device(f.acme, f.hq, "lin1", "linux")

	// The switch is read by those who see the organization; it is set by a person, of an organization that exists.
	if _, err := f.svc.SharedSetting(f.ctx, outsider, f.acme); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's administrator read the switch: %v", err)
	}
	if err := f.svc.SetShared(f.ctx, access.System("test"), f.acme, true); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("the system set the switch: %v", err)
	}
	if err := f.svc.SetShared(f.ctx, super, uuid.New(), true); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("the switch of an organization nobody has: %v", err)
	}
	if _, err := f.svc.Save(f.ctx, viewer, dev, shared(testPassword)); err == nil {
		t.Error("a read-only person saved a shared credential")
	}
	if _, err := f.svc.Capabilities(f.ctx, boss, uuid.New()); err == nil {
		t.Error("the rights on a device nobody has")
	}

	// Off by default: nobody saves one, and nobody is offered one.
	if on, err := f.svc.SharedEnabled(f.ctx, f.acme); err != nil || on {
		t.Fatalf("shared level before anyone turned it on: %v %v", on, err)
	}
	if _, err := f.svc.Save(f.ctx, siteAdmin, dev, shared(testPassword)); err == nil {
		t.Fatalf("saving a shared credential while it is off: %v", err)
	}

	// Only an organization administrator of that organization turns it on.
	for name, c := range map[string]func() error{
		"technician":      func() error { return f.svc.SetShared(f.ctx, tech, f.acme, true) },
		"site admin":      func() error { return f.svc.SetShared(f.ctx, siteAdmin, f.acme, true) },
		"another org":     func() error { return f.svc.SetShared(f.ctx, outsider, f.acme, true) },
		"unknown org":     func() error { return f.svc.SetShared(f.ctx, boss, uuid.New(), true) },
		"personal as set": func() error { _, err := f.svc.Save(f.ctx, tech, dev, shared("x")); return err },
	} {
		if err := c(); err == nil {
			t.Errorf("%s may turn the shared level on or save a shared credential", name)
		}
	}
	if err := f.svc.SetShared(f.ctx, boss, f.acme, true); err != nil {
		t.Fatal(err)
	}
	if on, _ := f.svc.SharedEnabled(f.ctx, f.acme); !on {
		t.Fatal("the switch did not turn on")
	}
	if on, err := f.svc.SharedEnabled(f.ctx, f.globex); err != nil || on {
		t.Errorf("another organization's switch moved: %v %v", on, err)
	}

	// Managing: site administrators and above, Windows only; a technician cannot.
	if _, err := f.svc.Save(f.ctx, tech, dev, shared(testPassword)); err == nil {
		t.Error("a technician saved a shared credential")
	}
	if _, err := f.svc.Save(f.ctx, siteAdmin, linux, shared(testPassword)); err == nil {
		t.Error("a shared credential was saved for a Linux computer")
	}
	bad := shared(testPassword)
	bad.Scope = "everyone"
	if _, err := f.svc.Save(f.ctx, siteAdmin, dev, bad); err == nil {
		t.Error("an unknown scope was accepted")
	}
	cr, err := f.svc.Save(f.ctx, siteAdmin, dev, shared(testPassword))
	if err != nil || cr.Scope != rdpcreds.ScopeDevice {
		t.Fatalf("saving a shared credential: %+v %v", cr, err)
	}
	again, err := f.svc.Save(f.ctx, boss, dev, shared("a new password"))
	if err != nil || again.ID != cr.ID {
		t.Fatalf("replacing it keeps one shared credential per device: %+v %v", again, err)
	}
	if n := f.count(`SELECT count(*) FROM device_rdp_credentials WHERE device_id = $1 AND scope = 'device' AND user_id IS NULL`, dev); n != 1 {
		t.Fatalf("shared rows: %d", n)
	}

	// Listed for those who may use it, beside their own, never for a viewer.
	mine, err := f.svc.Save(f.ctx, tech, dev, save("techs own"))
	if err != nil {
		t.Fatal(err)
	}
	list, err := f.svc.List(f.ctx, tech, dev)
	if err != nil || len(list) != 2 || list[0].ID != cr.ID && list[1].ID != cr.ID {
		t.Fatalf("list for the technician: %+v %v", list, err)
	}
	caps, err := f.svc.Capabilities(f.ctx, tech, dev)
	if err != nil || !caps.SharedEnabled || !caps.CanUseShared || caps.CanManageShared {
		t.Errorf("technician capabilities: %+v %v", caps, err)
	}
	if caps, _ = f.svc.Capabilities(f.ctx, siteAdmin, dev); !caps.CanManageShared {
		t.Errorf("site admin capabilities: %+v", caps)
	}

	// Use: the person's own and the shared one, each in a stepped-up session.
	fresh := f.session(techID, "10 seconds")
	o, err := f.svc.OpenForSession(f.ctx, use(f, cr.ID, dev, techID, fresh, f.acme, f.hq))
	if err != nil || string(o.Password) != "a new password" || o.Username != "svc-admin" {
		t.Fatalf("using the shared credential: %v", err)
	}
	if o, err = f.svc.OpenForSession(f.ctx, use(f, mine.ID, dev, techID, fresh, f.acme, f.hq)); err != nil || string(o.Password) != "techs own" {
		t.Fatalf("using the personal credential beside it: %v", err)
	}
	refused := func(name string, u rdpcreds.Use) {
		t.Helper()
		if _, err := f.svc.OpenForSession(f.ctx, u); !errors.Is(err, rdpcreds.ErrRefused) {
			t.Errorf("%s: %v", name, err)
		}
	}
	refused("no step-up", use(f, cr.ID, dev, techID, f.session(techID, ""), f.acme, f.hq))
	refused("another device", use(f, cr.ID, linux, techID, fresh, f.acme, f.hq))
	refused("a viewer", use(f, cr.ID, dev, viewerID, f.session(viewerID, "10 seconds"), f.acme, f.hq))
	if l, _ := f.svc.List(f.ctx, tech, f.device(f.acme, f.hq, "srv2", "windows")); len(l) != 0 {
		t.Errorf("a computer with none lists %v", l)
	}

	// A technician cannot delete the shared one; a site administrator can.
	if err := f.svc.Delete(f.ctx, tech, dev, cr.ID); err == nil {
		t.Error("a technician deleted the shared credential")
	}

	// Turned off: no use, no listing, no saving; the row is kept; a manager may still delete it.
	if err := f.svc.SetShared(f.ctx, boss, f.acme, false); err != nil {
		t.Fatal(err)
	}
	refused("switch off", use(f, cr.ID, dev, techID, fresh, f.acme, f.hq))
	if l, _ := f.svc.List(f.ctx, tech, dev); len(l) != 1 || l[0].Scope != rdpcreds.ScopeUser {
		t.Errorf("list with the switch off: %+v", l)
	}
	if _, err := f.svc.Save(f.ctx, siteAdmin, dev, shared("x")); err == nil {
		t.Error("saved with the switch off")
	}
	if f.count(`SELECT count(*) FROM device_rdp_credentials WHERE id = $1`, cr.ID) != 1 {
		t.Error("turning the switch off removed the credential")
	}
	if err := f.svc.SetShared(f.ctx, boss, f.acme, true); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.OpenForSession(f.ctx, use(f, cr.ID, dev, techID, fresh, f.acme, f.hq)); err != nil {
		t.Errorf("turned on again: %v", err)
	}
	if err := f.svc.Delete(f.ctx, siteAdmin, dev, cr.ID); err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM device_rdp_credentials WHERE scope = 'device'`) != 0 {
		t.Error("the shared credential is still there")
	}

	// 180 days unused is flagged, not deleted.
	old, err := f.svc.Save(f.ctx, siteAdmin, dev, shared(testPassword))
	if err != nil || old.Unused {
		t.Fatalf("a new shared credential: %+v %v", old, err)
	}
	f.exec(`UPDATE device_rdp_credentials SET created_at = now() - interval '181 days' WHERE id = $1`, old.ID)
	if l, _ := f.svc.List(f.ctx, siteAdmin, dev); !hasUnused(l) {
		t.Errorf("a shared credential unused for 181 days is not flagged: %+v", l)
	}
	f.exec(`UPDATE device_rdp_credentials SET last_used_at = now() - interval '2 days' WHERE id = $1`, old.ID)
	if l, _ := f.svc.List(f.ctx, siteAdmin, dev); hasUnused(l) {
		t.Errorf("a credential used 2 days ago is flagged: %+v", l)
	}

	// Audit: the switch, every save, use and refusal, and no password.
	acts := strings.Join(f.actions("rdp_credential."), " ")
	for _, want := range []string{"rdp_credential.shared_enabled:success", "rdp_credential.shared_disabled:success", "rdp_credential.created:success", "rdp_credential.replaced:success", "rdp_credential.deleted:success", "rdp_credential.used:success", "rdp_credential.use_denied:denied"} {
		if !strings.Contains(acts, want) {
			t.Errorf("no audit row %s in %s", want, acts)
		}
	}
	var all string
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT string_agg(details::text, ' ') FROM audit_log`).Scan(&all)
	})
	if strings.Contains(all, "T3st") || strings.Contains(all, "a new password") || strings.Contains(all, "techs own") {
		t.Error("a password reached the audit log")
	}

	// A device removed or moved loses its shared credential too.
	err = f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return rdpcreds.PurgeDevice(f.ctx, tx, audit.New(f.db, nil), siteAdmin.Actor, dev, f.acme, f.hq, "srv1", "device moved")
	})
	if err != nil || f.count(`SELECT count(*) FROM device_rdp_credentials WHERE device_id = $1`, dev) != 0 {
		t.Errorf("purge: %v", err)
	}
}

func hasUnused(l []rdpcreds.Credential) bool {
	for _, c := range l {
		if c.Unused {
			return true
		}
	}
	return false
}

// TestResealAfterKeyRotation: saved passwords sealed under the key that was
// rotated out are sealed again under the new one, personal and shared alike,
// so the old key can be dropped from EASYRMM_SECRET_KEYS_PREVIOUS.
func TestResealAfterKeyRotation(t *testing.T) {
	f := newFx(t)
	boss, bossID := f.user("boss@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	dev := f.device(f.acme, f.hq, "srv1", "windows")
	if err := f.svc.SetShared(f.ctx, boss, f.acme, true); err != nil {
		t.Fatal(err)
	}
	personal, err := f.svc.Save(f.ctx, boss, dev, save("personal pw"))
	if err != nil {
		t.Fatal(err)
	}
	sharedCr, err := f.svc.Save(f.ctx, boss, dev, shared("shared pw"))
	if err != nil {
		t.Fatal(err)
	}

	key2 := make([]byte, 32)
	_, _ = rand.Read(key2)
	rotated, err := secrets.NewSealer(secrets.Key{ID: "k2", Raw: key2}, secrets.Key{ID: "k1", Raw: f.key})
	if err != nil {
		t.Fatal(err)
	}
	principal := func(context.Context, uuid.UUID) (*rbac.Principal, error) { return f.principals[bossID], nil }
	svc := rdpcreds.New(f.db, audit.New(f.db, nil), rotated, principal)
	if n := f.count(`SELECT count(*) FROM device_rdp_credentials WHERE sealed_password LIKE 'v1.k1.%'`); n != 2 {
		t.Fatalf("sealed under the old key: %d", n)
	}
	if err := svc.Reseal(f.ctx); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM device_rdp_credentials WHERE sealed_password LIKE 'v1.k2.%'`); n != 2 {
		t.Fatalf("sealed under the new key: %d", n)
	}
	// Nothing is left to do, and nothing is audited twice.
	if err := svc.Reseal(f.ctx); err != nil {
		t.Fatal(err)
	}
	if got := f.actions("rdp_credential.resealed"); len(got) != 1 {
		t.Errorf("reseal audit rows: %v", got)
	}
	var details string
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT details::text FROM audit_log WHERE action = 'rdp_credential.resealed'`).Scan(&details)
	})
	if !strings.Contains(details, `"count": 2`) || strings.Contains(details, "pw") {
		t.Errorf("reseal audit details: %s", details)
	}

	// With the old key dropped, both still open.
	only, err := secrets.NewSealer(secrets.Key{ID: "k2", Raw: key2})
	if err != nil {
		t.Fatal(err)
	}
	svc = rdpcreds.New(f.db, audit.New(f.db, nil), only, principal)
	session := f.session(bossID, "5 seconds")
	for id, want := range map[uuid.UUID]string{personal.ID: "personal pw", sharedCr.ID: "shared pw"} {
		o, err := svc.OpenForSession(f.ctx, use(f, id, dev, bossID, session, f.acme, f.hq))
		if err != nil || string(o.Password) != want {
			t.Errorf("after dropping the old key: %v", err)
		}
	}

	// A key dropped too early is an error that names the row; the rest still move.
	key3 := make([]byte, 32)
	_, _ = rand.Read(key3)
	lone, _ := secrets.NewSealer(secrets.Key{ID: "k3", Raw: key3}, secrets.Key{ID: "k2", Raw: key2})
	f.exec(`UPDATE device_rdp_credentials SET sealed_password = 'v1.k9.AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' WHERE id = $1`, personal.ID)
	svc = rdpcreds.New(f.db, audit.New(f.db, nil), lone, principal)
	err = svc.Reseal(f.ctx)
	if err == nil || !strings.Contains(err.Error(), personal.ID.String()) {
		t.Errorf("a password that cannot be opened: %v", err)
	}
	if n := f.count(`SELECT count(*) FROM device_rdp_credentials WHERE sealed_password LIKE 'v1.k3.%'`); n != 1 {
		t.Errorf("the others were not moved: %d", n)
	}
}

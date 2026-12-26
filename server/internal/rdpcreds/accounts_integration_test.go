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

func acct(pw string, scope string) rdpcreds.SaveInput {
	return rdpcreds.SaveInput{Scope: scope, Label: "Default admin", Domain: "CORP", Username: "hv-admin", Password: []byte(pw)}
}

func ids(list []rdpcreds.Candidate) []string {
	var out []string
	for _, c := range list {
		out = append(out, c.Level+":"+c.Scope)
	}
	return out
}

// TestSavedAccountLevels: an account kept at an organization, a site or a group is sealed, audited, never listed with its
// password, and resolved for a computer from the lowest level up (device, group, site, organization), the person's own
// before the shared one.
func TestSavedAccountLevels(t *testing.T) {
	f := newFx(t)
	boss, _ := f.user("boss@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	tech, techID := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	viewer, _ := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	outsider, _ := f.user("out@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.globex})
	dev := f.device(f.acme, f.hq, "hv1", "windows")
	group := f.id(`INSERT INTO device_groups (organization_id, site_id, name) VALUES ($1, $2, 'Servers') RETURNING id`, f.acme, f.hq)
	f.exec(`UPDATE devices SET device_group_id = $2 WHERE id = $1`, dev, group)
	org := rdpcreds.Target{Level: rdpcreds.LevelOrganization, ID: f.acme}
	site := rdpcreds.Target{Level: rdpcreds.LevelSite, ID: f.hq}
	grp := rdpcreds.Target{Level: rdpcreds.LevelGroup, ID: group}

	// Another organization's administrator does not see this organization's levels.
	if _, _, err := f.svc.ListAccounts(f.ctx, outsider, org); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization read the levels: %v", err)
	}
	if _, err := f.svc.SaveAccount(f.ctx, outsider, org, rdpcreds.AccountHost, acct(testPassword, "")); err == nil {
		t.Error("another organization saved an account here")
	}
	if _, err := f.svc.SaveAccount(f.ctx, viewer, org, rdpcreds.AccountHost, acct(testPassword, "")); err == nil {
		t.Error("a read-only person saved an account")
	}
	if _, err := f.svc.SaveAccount(f.ctx, boss, org, "nobody", acct(testPassword, "")); err == nil {
		t.Error("an unknown purpose was accepted")
	}
	if _, err := f.svc.SaveAccount(f.ctx, boss, rdpcreds.Target{Level: "planet", ID: f.acme}, rdpcreds.AccountHost, acct(testPassword, "")); err == nil {
		t.Error("an unknown level was accepted")
	}

	// A shared account needs the organization's switch and the manage permission; a technician's own does not.
	if _, err := f.svc.SaveAccount(f.ctx, boss, org, rdpcreds.AccountHost, acct(testPassword, rdpcreds.ScopeShared)); err == nil {
		t.Error("a shared account was saved while the shared level is off")
	}
	if err := f.svc.SetShared(f.ctx, boss, f.acme, true); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.SaveAccount(f.ctx, tech, org, rdpcreds.AccountHost, acct(testPassword, rdpcreds.ScopeShared)); err == nil {
		t.Error("a technician saved a shared account")
	}
	orgHost, err := f.svc.SaveAccount(f.ctx, boss, org, rdpcreds.AccountHost, acct(testPassword, rdpcreds.ScopeShared))
	if err != nil || orgHost.Level != "organization" || orgHost.Scope != "shared" || orgHost.TargetName != "Acme" {
		t.Fatalf("saving the organization's host account: %+v %v", orgHost, err)
	}
	if _, err := f.svc.SaveAccount(f.ctx, boss, org, rdpcreds.AccountHost, acct("another", rdpcreds.ScopeShared)); err == nil {
		t.Error("a second account took the first one's label")
	}
	change := acct("a new password", "")
	if again, err := f.svc.UpdateAccount(f.ctx, boss, orgHost.ID, change); err != nil || again.ID != orgHost.ID || !again.IsDefault {
		t.Fatalf("an edit keeps the account and its default: %+v %v", again, err)
	}
	if n := f.count(`SELECT count(*) FROM saved_accounts WHERE organization_id = $1`, f.acme); n != 1 {
		t.Fatalf("rows after an edit: %d", n)
	}
	var sealed string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT sealed_password FROM saved_accounts WHERE id = $1`, orgHost.ID).Scan(&sealed)
	}); err != nil {
		t.Fatal(err)
	}
	if sealed == "" || strings.Contains(sealed, "new password") {
		t.Errorf("stored value: %q", sealed)
	}
	siteGuest, err := f.svc.SaveAccount(f.ctx, boss, site, rdpcreds.AccountGuest, acct("site guest", rdpcreds.ScopeShared))
	if err != nil || siteGuest.Level != "site" || siteGuest.TargetName != "HQ" {
		t.Fatalf("site account: %+v %v", siteGuest, err)
	}
	grpGuest, err := f.svc.SaveAccount(f.ctx, boss, grp, rdpcreds.AccountGuest, acct("group guest", rdpcreds.ScopeShared))
	if err != nil || grpGuest.Level != "group" {
		t.Fatalf("group account: %+v %v", grpGuest, err)
	}
	techOwn, err := f.svc.SaveAccount(f.ctx, tech, site, rdpcreds.AccountGuest, acct("tech own", ""))
	if err != nil || techOwn.Scope != "user" {
		t.Fatalf("a technician's own site account: %+v %v", techOwn, err)
	}

	// The list: no password anywhere in it; the technician sees their own and the shared ones, the viewer nothing.
	list, caps, err := f.svc.ListAccounts(f.ctx, tech, site)
	if err != nil || len(list) != 2 || !caps.CanUseShared || caps.CanManageShared {
		t.Fatalf("technician's site list: %+v %+v %v", list, caps, err)
	}
	if list, _, _ = f.svc.ListAccounts(f.ctx, viewer, site); len(list) != 0 {
		t.Errorf("a read-only person sees accounts: %+v", list)
	}
	// Another person's own account is not listed or deleted.
	if list, _, _ = f.svc.ListAccounts(f.ctx, boss, site); len(list) != 1 {
		t.Errorf("the administrator sees the technician's own account: %+v", list)
	}
	if err := f.svc.DeleteAccount(f.ctx, boss, techOwn.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("deleting another person's own account: %v", err)
	}

	// Resolve: guest goes group (shared) -> site (own, then shared) -> nothing at the organization; host only the organization's.
	got, err := f.svc.Resolve(f.ctx, tech, dev, rdpcreds.AccountGuest)
	if err != nil || strings.Join(ids(got), ",") != "group:shared,site:user,site:shared" {
		t.Fatalf("guest chain: %v %v", ids(got), err)
	}
	got, err = f.svc.Resolve(f.ctx, tech, dev, rdpcreds.AccountHost)
	if err != nil || strings.Join(ids(got), ",") != "organization:shared" {
		t.Fatalf("host chain: %v %v", ids(got), err)
	}
	// A device's own credential wins over every level above it; for a host it must be marked for consoles.
	devCr, err := f.svc.Save(f.ctx, tech, dev, save("device own"))
	if err != nil {
		t.Fatal(err)
	}
	got, _ = f.svc.Resolve(f.ctx, tech, dev, rdpcreds.AccountGuest)
	if len(got) == 0 || got[0].ID != devCr.ID || got[0].Level != rdpcreds.LevelDevice {
		t.Errorf("the device's own credential does not come first: %v", ids(got))
	}
	got, _ = f.svc.Resolve(f.ctx, tech, dev, rdpcreds.AccountHost)
	if len(got) != 1 || got[0].Level != "organization" {
		t.Errorf("an unmarked device credential was offered for a console: %v", ids(got))
	}
	if err := f.svc.SetAllowedForVMConsole(f.ctx, tech, dev, devCr.ID, true); err != nil {
		t.Fatal(err)
	}
	if got, _ = f.svc.Resolve(f.ctx, tech, dev, rdpcreds.AccountHost); len(got) != 2 || got[0].ID != devCr.ID {
		t.Errorf("a marked device credential comes first for a console: %v", ids(got))
	}
	if got, _ = f.svc.Resolve(f.ctx, outsider, dev, rdpcreds.AccountGuest); got != nil {
		t.Errorf("another organization resolved this computer's accounts: %v", got)
	}

	// Use: each account opens for a computer under its level, in a stepped-up session, and for no other.
	fresh := f.session(techID, "10 seconds")
	hostUse := rdpcreds.HypervUse{Purpose: rdpcreds.PurposeConsole, VMID: "vm1", Use: use(f, orgHost.ID, dev, techID, fresh, f.acme, f.hq)}
	op, err := f.svc.OpenForHyperv(f.ctx, hostUse)
	if err != nil || string(op.Password) != "a new password" || op.Username != "hv-admin" || op.Domain != "CORP" {
		t.Fatalf("opening the organization's host account: %+v %v", op, err)
	}
	guestUse := rdpcreds.HypervUse{Purpose: rdpcreds.PurposeGuestRDP, VMID: "vm1", Use: use(f, orgHost.ID, dev, techID, fresh, f.acme, f.hq)}
	if _, err := f.svc.OpenForHyperv(f.ctx, guestUse); !errors.Is(err, rdpcreds.ErrRefused) {
		t.Errorf("a host account opened a guest session: %v", err)
	}
	guestUse.CredentialID = grpGuest.ID
	if op, err = f.svc.OpenForHyperv(f.ctx, guestUse); err != nil || string(op.Password) != "group guest" {
		t.Fatalf("opening the group's guest account: %v", err)
	}
	if op, err = f.svc.OpenForSession(f.ctx, use(f, siteGuest.ID, dev, techID, fresh, f.acme, f.hq)); err != nil || string(op.Password) != "site guest" {
		t.Fatalf("opening the site's account for a device's remote desktop: %v", err)
	}
	// A computer outside the group or the site does not use their accounts.
	other := f.device(f.acme, f.hq, "plain", "windows")
	if _, err = f.svc.OpenForSession(f.ctx, use(f, grpGuest.ID, other, techID, fresh, f.acme, f.hq)); !errors.Is(err, rdpcreds.ErrRefused) {
		t.Errorf("a group's account opened for a computer outside the group: %v", err)
	}
	foreign := f.device(f.globex, f.gh, "far", "windows")
	if _, err = f.svc.OpenForSession(f.ctx, use(f, siteGuest.ID, foreign, techID, fresh, f.globex, f.gh)); !errors.Is(err, rdpcreds.ErrRefused) {
		t.Errorf("a site's account opened for another organization's computer: %v", err)
	}
	// Another person's own account is refused; an old step-up is refused; the switch off stops a shared one.
	bobSession := f.session(techID, "10 seconds")
	if _, err = f.svc.OpenForSession(f.ctx, use(f, techOwn.ID, dev, uuid.New(), bobSession, f.acme, f.hq)); !errors.Is(err, rdpcreds.ErrRefused) {
		t.Errorf("another person opened a personal account: %v", err)
	}
	stale := f.session(techID, "30 minutes")
	if _, err = f.svc.OpenForSession(f.ctx, use(f, siteGuest.ID, dev, techID, stale, f.acme, f.hq)); !errors.Is(err, rdpcreds.ErrRefused) {
		t.Errorf("an account opened without a recent step-up: %v", err)
	}
	if err := f.svc.SetShared(f.ctx, boss, f.acme, false); err != nil {
		t.Fatal(err)
	}
	if _, err = f.svc.OpenForSession(f.ctx, use(f, siteGuest.ID, dev, techID, fresh, f.acme, f.hq)); !errors.Is(err, rdpcreds.ErrRefused) {
		t.Errorf("a shared account opened with the shared level off: %v", err)
	}
	if got, _ = f.svc.Resolve(f.ctx, tech, dev, rdpcreds.AccountGuest); len(got) != 2 {
		t.Errorf("with the switch off only the person's own accounts resolve: %v", ids(got))
	}

	// Delete: a manager removes a shared account even while the switch is off; the audit shows every step, never a password.
	if err := f.svc.DeleteAccount(f.ctx, boss, grpGuest.ID); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.DeleteAccount(f.ctx, tech, techOwn.ID); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.DeleteAccount(f.ctx, tech, orgHost.ID); err == nil {
		t.Error("a technician deleted a shared account")
	}
	// Removing the group takes its accounts with it.
	g2, err := f.svc.SaveAccount(f.ctx, boss, rdpcreds.Target{Level: rdpcreds.LevelOrganization, ID: f.acme}, rdpcreds.AccountGuest, acct("x", ""))
	if err != nil || g2.Scope != "user" {
		t.Fatal(err)
	}
	var leaked int
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM audit_log WHERE details::text LIKE '%new password%' OR details::text LIKE '%group guest%'`).Scan(&leaked)
	})
	if leaked != 0 {
		t.Errorf("a password reached the audit log")
	}
	if n := len(f.actions("rdp_credential.")); n < 12 {
		t.Errorf("audit rows: %d", n)
	}
}

// TestSavedAccountsCascade: removing a site or a group removes the accounts kept at it.
func TestSavedAccountsCascade(t *testing.T) {
	f := newFx(t)
	boss, _ := f.user("boss@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	group := f.id(`INSERT INTO device_groups (organization_id, site_id, name) VALUES ($1, $2, 'Servers') RETURNING id`, f.acme, f.hq)
	if _, err := f.svc.SaveAccount(f.ctx, boss, rdpcreds.Target{Level: rdpcreds.LevelGroup, ID: group}, rdpcreds.AccountGuest, acct("pw", "")); err != nil {
		t.Fatal(err)
	}
	f.exec(`DELETE FROM device_groups WHERE id = $1`, group)
	if n := f.count(`SELECT count(*) FROM saved_accounts`); n != 0 {
		t.Errorf("accounts left after the group went: %d", n)
	}
}

// TestAccountsResealAfterKeyRotation: the passwords of group, site and organization accounts move to the new key with the rest, and a
// key dropped too early is an error that names the row.
func TestAccountsResealAfterKeyRotation(t *testing.T) {
	f := newFx(t)
	boss, bossID := f.user("boss@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	if err := f.svc.SetShared(f.ctx, boss, f.acme, true); err != nil {
		t.Fatal(err)
	}
	site, err := f.svc.SaveAccount(f.ctx, boss, rdpcreds.Target{Level: rdpcreds.LevelSite, ID: f.hq}, rdpcreds.AccountGuest, acct("site pw", rdpcreds.ScopeShared))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.SaveAccount(f.ctx, boss, rdpcreds.Target{Level: rdpcreds.LevelOrganization, ID: f.acme}, rdpcreds.AccountHost, acct("org pw", "")); err != nil {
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
	if err := svc.Reseal(f.ctx); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM saved_accounts WHERE sealed_password LIKE 'v1.k2.%'`); n != 2 {
		t.Fatalf("sealed under the new key: %d", n)
	}
	// With the old key dropped, the site's account still opens.
	only, _ := secrets.NewSealer(secrets.Key{ID: "k2", Raw: key2})
	svc = rdpcreds.New(f.db, audit.New(f.db, nil), only, principal)
	dev := f.device(f.acme, f.hq, "srv1", "windows")
	session := f.session(bossID, "5 seconds")
	if o, err := svc.OpenForSession(f.ctx, use(f, site.ID, dev, bossID, session, f.acme, f.hq)); err != nil || string(o.Password) != "site pw" {
		t.Errorf("after dropping the old key: %v", err)
	}
	// A key dropped too early names the row, and the other still moves.
	key3 := make([]byte, 32)
	_, _ = rand.Read(key3)
	lone, _ := secrets.NewSealer(secrets.Key{ID: "k3", Raw: key3}, secrets.Key{ID: "k2", Raw: key2})
	f.exec(`UPDATE saved_accounts SET sealed_password = 'v1.k9.AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' WHERE id = $1`, site.ID)
	svc = rdpcreds.New(f.db, audit.New(f.db, nil), lone, principal)
	err = svc.Reseal(f.ctx)
	if err == nil || !strings.Contains(err.Error(), site.ID.String()) {
		t.Errorf("a password that cannot be opened: %v", err)
	}
	if n := f.count(`SELECT count(*) FROM saved_accounts WHERE sealed_password LIKE 'v1.k3.%'`); n != 1 {
		t.Errorf("the other was not moved: %d", n)
	}
}

// TestSavedAccountEdges: what is refused at the edges: unknown purposes, computers and accounts, an account of another
// organization, a person who may not delete, and an account the organization's switch has stopped.
func TestSavedAccountEdges(t *testing.T) {
	f := newFx(t)
	boss, bossID := f.user("boss@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	viewer, _ := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	outsider, _ := f.user("out@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.globex})
	dev := f.device(f.acme, f.hq, "hv1", "windows")
	foreign := f.device(f.globex, f.gh, "far", "windows")
	org := rdpcreds.Target{Level: rdpcreds.LevelOrganization, ID: f.acme}

	if _, err := f.svc.Resolve(f.ctx, boss, dev, "nobody"); err == nil {
		t.Error("an unknown purpose resolved")
	}
	if _, err := f.svc.Resolve(f.ctx, boss, uuid.New(), rdpcreds.AccountGuest); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a computer nobody has: %v", err)
	}
	if _, err := f.svc.Resolve(f.ctx, outsider, dev, rdpcreds.AccountGuest); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's computer: %v", err)
	}
	if err := f.svc.DeleteAccount(f.ctx, boss, uuid.New()); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("an account nobody has: %v", err)
	}

	mine, err := f.svc.SaveAccount(f.ctx, boss, org, rdpcreds.AccountGuest, acct("pw", ""))
	if err != nil {
		t.Fatal(err)
	}
	if err := f.svc.DeleteAccount(f.ctx, outsider, mine.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization deleted an account: %v", err)
	}
	if err := f.svc.DeleteAccount(f.ctx, viewer, mine.ID); err == nil {
		t.Error("a read-only person deleted an account")
	}
	// An account never opens for another organization's computer, nor for an id that is no account at all.
	session := f.session(bossID, "5 seconds")
	if _, err := f.svc.OpenForSession(f.ctx, use(f, mine.ID, foreign, bossID, session, f.globex, f.gh)); !errors.Is(err, rdpcreds.ErrRefused) {
		t.Errorf("an organization's account opened for another organization's computer: %v", err)
	}
	if _, err := f.svc.OpenForSession(f.ctx, use(f, uuid.New(), dev, bossID, session, f.acme, f.hq)); !errors.Is(err, rdpcreds.ErrRefused) {
		t.Errorf("an id that is no account: %v", err)
	}
	// A site's account is refused for another site of the same organization.
	other := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, f.acme)
	if err := f.svc.SetShared(f.ctx, boss, f.acme, true); err != nil {
		t.Fatal(err)
	}
	siteAcct, err := f.svc.SaveAccount(f.ctx, boss, rdpcreds.Target{Level: rdpcreds.LevelSite, ID: f.hq}, rdpcreds.AccountGuest, acct("site pw", rdpcreds.ScopeShared))
	if err != nil {
		t.Fatal(err)
	}
	branch := f.device(f.acme, other, "branch-pc", "windows")
	if _, err := f.svc.OpenForSession(f.ctx, use(f, siteAcct.ID, branch, bossID, session, f.acme, other)); !errors.Is(err, rdpcreds.ErrRefused) {
		t.Errorf("a site's account opened for another site's computer: %v", err)
	}
	// With no remote desktop right nothing resolves, and a computer of the dev scope's outside is not there either.
	if got, err := f.svc.Resolve(f.ctx, viewer, dev, rdpcreds.AccountGuest); err != nil || len(got) != 0 {
		t.Errorf("a read-only person resolved accounts: %v %v", got, err)
	}
	// The list of an organization's accounts says what the caller may do, and is empty for a person without the right.
	list, caps, err := f.svc.ListAccounts(f.ctx, viewer, org)
	if err != nil || len(list) != 0 || caps.CanSave || caps.CanManageShared {
		t.Errorf("a read-only person's view: %v %+v %v", list, caps, err)
	}
}

// TestSavedAccountRefusals: the refusals around the shared level and around deleting an account: a person who cannot see the
// organization is told there is none, a technician cannot switch the shared level, a caller with no principal is forbidden, an
// account that is not there or is another person's own is not found, and another organization cannot delete one.
func TestSavedAccountRefusals(t *testing.T) {
	f := newFx(t)
	boss, _ := f.user("edge-boss@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	tech, _ := f.user("edge-tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	other, _ := f.user("edge-tech2@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	outsider, _ := f.user("edge-out@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.globex})
	org := rdpcreds.Target{Level: rdpcreds.LevelOrganization, ID: f.acme}

	if on, err := f.svc.SharedSetting(f.ctx, tech, f.acme); err != nil || on {
		t.Errorf("the shared setting for a technician: %v %v", on, err)
	}
	if _, err := f.svc.SharedSetting(f.ctx, outsider, f.acme); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization read the shared setting: %v", err)
	}
	if err := f.svc.SetShared(f.ctx, tech, f.acme, true); err == nil {
		t.Error("a technician switched the shared level")
	}
	if err := f.svc.SetShared(f.ctx, access.Caller{}, f.acme, true); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("a caller with no principal switched the shared level: %v", err)
	}
	if err := f.svc.SetShared(f.ctx, boss, f.acme, true); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.SetShared(f.ctx, boss, f.acme, false); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.SetShared(f.ctx, boss, f.acme, true); err != nil {
		t.Fatal(err)
	}

	own, err := f.svc.SaveAccount(f.ctx, tech, org, rdpcreds.AccountHost, acct(testPassword, rdpcreds.ScopeUser))
	if err != nil {
		t.Fatal(err)
	}
	shared, err := f.svc.SaveAccount(f.ctx, boss, org, rdpcreds.AccountHost, acct(testPassword, rdpcreds.ScopeShared))
	if err != nil {
		t.Fatal(err)
	}
	if err := f.svc.DeleteAccount(f.ctx, tech, uuid.New()); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("an account that is not there: %v", err)
	}
	if err := f.svc.DeleteAccount(f.ctx, other, own.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another person's own account: %v", err)
	}
	if err := f.svc.DeleteAccount(f.ctx, outsider, shared.ID); err == nil {
		t.Error("another organization deleted a shared account")
	}
	if err := f.svc.DeleteAccount(f.ctx, tech, shared.ID); err == nil {
		t.Error("a technician deleted a shared account")
	}
	if err := f.svc.DeleteAccount(f.ctx, tech, own.ID); err != nil {
		t.Errorf("a person deleting their own account: %v", err)
	}
	if err := f.svc.DeleteAccount(f.ctx, boss, shared.ID); err != nil {
		t.Errorf("the organization's administrator deleting a shared account: %v", err)
	}
	if _, _, err := f.svc.ListAccounts(f.ctx, boss, rdpcreds.Target{Level: rdpcreds.LevelGroup, ID: uuid.New()}); err == nil {
		t.Error("the accounts of a group that is not there were listed")
	}

	// What a save refuses before it keeps anything: an unknown scope and an account with no name or no password.
	if _, err := f.svc.SaveAccount(f.ctx, boss, org, rdpcreds.AccountHost, acct(testPassword, "weird")); err == nil {
		t.Error("an unknown scope was accepted")
	}
	if _, err := f.svc.SaveAccount(f.ctx, boss, org, rdpcreds.AccountHost, rdpcreds.SaveInput{Scope: rdpcreds.ScopeUser, Domain: "CORP"}); err == nil {
		t.Error("an account with no user name and no password was accepted")
	}
	// The console flag of a credential that is not on the device is not found, and one the caller may not use is refused.
	dev := f.device(f.acme, f.hq, "edge-hv", "windows")
	if err := f.svc.SetAllowedForVMConsole(f.ctx, boss, dev, uuid.New(), true); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("the console flag of a credential that is not there: %v", err)
	}
	if err := f.svc.SetAllowedForVMConsole(f.ctx, outsider, dev, uuid.New(), true); err == nil {
		t.Error("another organization set a console flag")
	}
}

// TestSeveralSavedAccounts (ADR-0126): a level keeps several accounts for a purpose; the first of a slot is its default,
// the default can be moved, an edit without a password keeps it, deleting the default promotes the oldest that is left,
// and Resolve returns every one with each slot's default first.
func TestSeveralSavedAccounts(t *testing.T) {
	f := newFx(t)
	boss, bossID := f.user("boss@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	tech, _ := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	outsider, _ := f.user("out@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.globex})
	dev := f.device(f.acme, f.hq, "srv1", "windows")
	site := rdpcreds.Target{Level: rdpcreds.LevelSite, ID: f.hq}
	org := rdpcreds.Target{Level: rdpcreds.LevelOrganization, ID: f.acme}
	if err := f.svc.SetShared(f.ctx, boss, f.acme, true); err != nil {
		t.Fatal(err)
	}
	add := func(at rdpcreds.Target, scope, label, pw string) *rdpcreds.Account {
		t.Helper()
		a, err := f.svc.SaveAccount(f.ctx, boss, at, rdpcreds.AccountGuest, rdpcreds.SaveInput{Scope: scope, Label: label, Username: "svc", Password: []byte(pw)})
		if err != nil {
			t.Fatal(err)
		}
		return a
	}
	zed := add(site, rdpcreds.ScopeShared, "Zed", "zed pw")
	alpha := add(site, rdpcreds.ScopeShared, "alpha", "alpha pw")
	mine := add(site, rdpcreds.ScopeUser, "Mine", "mine pw")
	mine2 := add(site, rdpcreds.ScopeUser, "Zed", "mine 2 pw") // another scope: the label is free
	top := add(org, rdpcreds.ScopeShared, "Zed", "org pw")
	if !zed.IsDefault || alpha.IsDefault || !mine.IsDefault || mine2.IsDefault || !top.IsDefault {
		t.Fatalf("the first of each slot is its default: %v %v %v %v %v", zed.IsDefault, alpha.IsDefault, mine.IsDefault, mine2.IsDefault, top.IsDefault)
	}
	var invalid error
	_, invalid = f.svc.SaveAccount(f.ctx, boss, site, rdpcreds.AccountGuest, rdpcreds.SaveInput{Scope: rdpcreds.ScopeShared, Label: "ALPHA", Username: "svc", Password: []byte("x")})
	if invalid == nil {
		t.Error("a label differing only in case was accepted")
	}
	// No label: the user name is used, cut to the longest label.
	long := strings.Repeat("é", 80)
	if a, err := f.svc.SaveAccount(f.ctx, boss, org, rdpcreds.AccountGuest, rdpcreds.SaveInput{Username: long, Password: []byte("x")}); err != nil || len(a.Label) > 100 || a.Label == "" {
		t.Errorf("a long user name without a label: %v %v", a, err)
	}

	order := func() string {
		t.Helper()
		got, err := f.svc.Resolve(f.ctx, boss, dev, rdpcreds.AccountGuest)
		if err != nil {
			t.Fatal(err)
		}
		var out []string
		for _, c := range got {
			d := ""
			if c.IsDefault {
				d = "*"
			}
			out = append(out, c.Level+":"+c.Scope+":"+c.Label[:min(len(c.Label), 5)]+d)
		}
		return strings.Join(out, ",")
	}
	want := "site:user:Mine*,site:user:Zed,site:shared:Zed*,site:shared:alpha,organization:user:" + long[:5] + "*,organization:shared:Zed*"
	if got := order(); got != want {
		t.Fatalf("resolve order:\n got %s\nwant %s", got, want)
	}

	// Another organization and a technician cannot move a shared default.
	if _, err := f.svc.SetDefaultAccount(f.ctx, outsider, alpha.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization set a default: %v", err)
	}
	if _, err := f.svc.UpdateAccount(f.ctx, outsider, alpha.ID, rdpcreds.SaveInput{Username: "x"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization edited an account: %v", err)
	}
	if _, err := f.svc.SetDefaultAccount(f.ctx, tech, alpha.ID); err == nil {
		t.Error("a technician set a shared default")
	}
	if _, err := f.svc.SetDefaultAccount(f.ctx, tech, mine2.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a person set another's default: %v", err)
	}
	if a, err := f.svc.SetDefaultAccount(f.ctx, boss, alpha.ID); err != nil || !a.IsDefault {
		t.Fatalf("setting the default: %+v %v", a, err)
	}
	if n := f.count(`SELECT count(*) FROM saved_accounts WHERE site_id = $1 AND scope = 'shared' AND is_default`, f.hq); n != 1 {
		t.Fatalf("shared defaults at the site: %d", n)
	}
	if !strings.Contains(order(), "site:shared:alpha*,site:shared:Zed,") {
		t.Errorf("the new default does not come first: %s", order())
	}

	// An edit without a password keeps the saved one; the label of another account in the slot is refused.
	if _, err := f.svc.UpdateAccount(f.ctx, boss, alpha.ID, rdpcreds.SaveInput{Label: "zed", Username: "svc"}); err == nil {
		t.Error("an edit took another account's label")
	}
	if a, err := f.svc.UpdateAccount(f.ctx, boss, alpha.ID, rdpcreds.SaveInput{Label: "Alpha", Domain: "NEW", Username: "renamed"}); err != nil || a.Domain != "NEW" || a.Username != "renamed" {
		t.Fatalf("editing: %+v %v", a, err)
	}
	session := f.session(bossID, "5 seconds")
	op, err := f.svc.OpenForSession(f.ctx, use(f, alpha.ID, dev, bossID, session, f.acme, f.hq))
	if err != nil || string(op.Password) != "alpha pw" || op.Username != "renamed" {
		t.Fatalf("the password an edit kept: %v", err)
	}

	// Deleting the default promotes the oldest left; deleting the last leaves none.
	if err := f.svc.DeleteAccount(f.ctx, boss, alpha.ID); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(order(), "site:shared:Zed*,") {
		t.Errorf("no account was promoted: %s", order())
	}
	if err := f.svc.DeleteAccount(f.ctx, boss, zed.ID); err != nil {
		t.Fatal(err)
	}
	if next := add(site, rdpcreds.ScopeShared, "Fresh", "pw"); !next.IsDefault {
		t.Error("the first account of an emptied slot is not its default")
	}

	// What is refused: a scope that is none, an edit with no user name, and with the shared level off a shared edit.
	if _, err := f.svc.SaveAccount(f.ctx, boss, site, rdpcreds.AccountGuest, acct("pw", "everyone")); err == nil {
		t.Error("an unknown scope was accepted")
	}
	if _, err := f.svc.UpdateAccount(f.ctx, boss, mine.ID, rdpcreds.SaveInput{}); err == nil {
		t.Error("an edit with no user name was accepted")
	}
	if _, err := f.svc.UpdateAccount(f.ctx, boss, uuid.New(), rdpcreds.SaveInput{Username: "x"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("editing an account nobody has: %v", err)
	}
	if err := f.svc.SetShared(f.ctx, boss, f.acme, false); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.SetDefaultAccount(f.ctx, boss, top.ID); err == nil {
		t.Error("a shared default was set with the shared level off")
	}

	// Row security: a session scoped to another organization sees none of the rows.
	var seen int
	err = f.db.ReadTx(f.ctx, database.Scope{Orgs: []uuid.UUID{f.globex}}, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM saved_accounts`).Scan(&seen)
	})
	if err != nil || seen != 0 {
		t.Errorf("another organization's scope reads %d rows: %v", seen, err)
	}
	if n := len(f.actions("rdp_credential.default_changed")); n != 1 {
		t.Errorf("default changes audited: %d", n)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE details::text LIKE '%alpha pw%'`); n != 0 {
		t.Error("a password reached the audit log")
	}
}

// TestSavedAccountSafety: a caller with no person behind it gets nothing; a stored password that was altered is refused and
// audited, not used; a shared account is flagged as unused by its last use, not its age; and a computer's own credential
// saved with no label takes the user name.
func TestSavedAccountSafety(t *testing.T) {
	f := newFx(t)
	boss, bossID := f.user("boss@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	dev := f.device(f.acme, f.hq, "srv1", "windows")
	site := rdpcreds.Target{Level: rdpcreds.LevelSite, ID: f.hq}
	if err := f.svc.SetShared(f.ctx, boss, f.acme, true); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.SaveAccount(f.ctx, access.Caller{}, site, rdpcreds.AccountGuest, acct("pw", "")); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("a caller with no principal saved an account: %v", err)
	}
	a, err := f.svc.SaveAccount(f.ctx, boss, site, rdpcreds.AccountGuest, acct("pw", rdpcreds.ScopeShared))
	if err != nil {
		t.Fatal(err)
	}
	f.exec(`UPDATE saved_accounts SET created_at = now() - interval '400 days', last_used_at = now() - interval '1 day' WHERE id = $1`, a.ID)
	list, _, err := f.svc.ListAccounts(f.ctx, boss, site)
	if err != nil || len(list) != 1 || list[0].Unused {
		t.Errorf("an old account used yesterday: %+v %v", list, err)
	}
	f.exec(`UPDATE saved_accounts SET sealed_password = 'v1.k1.AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' WHERE id = $1`, a.ID)
	session := f.session(bossID, "5 seconds")
	if _, err := f.svc.OpenForSession(f.ctx, use(f, a.ID, dev, bossID, session, f.acme, f.hq)); !errors.Is(err, rdpcreds.ErrRefused) {
		t.Errorf("an altered password was opened: %v", err)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'rdp_credential.use_denied' AND details->>'reason' = 'credential cannot be opened'`); n != 1 {
		t.Errorf("refusals audited: %d", n)
	}
	own, err := f.svc.Save(f.ctx, boss, dev, rdpcreds.SaveInput{Username: "local-admin", Password: []byte("pw")})
	if err != nil || own.Label != "local-admin" {
		t.Errorf("a credential with no label: %+v %v", own, err)
	}
}

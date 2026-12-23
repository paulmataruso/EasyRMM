//go:build integration

package keystore_test

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

const secondPass = "a second passphrase for the console"

// counts reads the re-check report as "fine/checking/again/waiting/lost".
func counts(r keystore.RecheckReport) string {
	return fmt.Sprintf("%d/%d/%d/%d/%d", r.Fine, r.Checking, r.Again, r.Waiting, r.Lost)
}

// TestEscrowIsCheckedAgainAfterARestore: the keystore is restored from its
// recovery file; every escrowed key is then opened again by the restored
// keystore. A key that still opens is fine; one that does not is reported to
// be escrowed again, which the console asks the device for and which ends fine;
// a key of an organization whose KEK version did not come back is reported lost
// and is not asked for again.
func TestEscrowIsCheckedAgainAfterARestore(t *testing.T) {
	s := newSetupFx(t, true)
	s.hq = s.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, s.acme)
	s.globex = s.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	s.gh = s.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Plant') RETURNING id`, s.globex)
	s.vol, s.prot = `\\?\Volume{11111111-1111-1111-1111-111111111111}\`, "{AAAAAAAA-0000-0000-0000-000000000001}"
	orgAdmin, octx := s.person("org-admin@example.com", rbac.RoleOrgAdmin)
	s.step.set(orgAdmin.Actor.ID, true)
	admin, ctx := s.super("root@example.com")

	res, err := s.svc.SetUp(ctx, admin, keystore.ModePassphrase, []byte(setupPass))
	if err != nil {
		t.Fatal(err)
	}
	file, err := s.svc.RecoveryFile(ctx, admin)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := s.svc.ConfirmRecovery(ctx, admin, 1); err != nil {
		t.Fatal(err)
	}

	// Three devices with a key in escrow: two at Acme, one at Globex.
	pc1, pc2 := s.device(s.acme, s.hq, "pc1", "windows"), s.device(s.acme, s.hq, "pc2", "windows")
	pc3 := s.device(s.globex, s.gh, "pc3", "windows")
	escrow := func(id, org, site uuid.UUID, password string) {
		t.Helper()
		dev := s.dv(id, org, site)
		key, pub := s.instruction(dev)
		s.report(dev, s.vol, s.prot)
		if ans, err := s.svc.Upload(s.ctx, dev, netip.Addr{}, s.record(dev, key, pub, s.vol, s.prot, password)); err != nil || ans.State != agentproto.EscrowVerified {
			t.Fatalf("escrow: %+v %v", ans, err)
		}
	}
	escrow(pc1, s.acme, s.hq, password1)
	escrow(pc2, s.acme, s.hq, password2)
	escrow(pc3, s.globex, s.gh, password1)

	// Before any restore there is no re-check to report, and only a platform
	// administrator may see one.
	if r, err := s.svc.RecheckResults(ctx, admin); err != nil || r.Run != nil || len(r.Devices) != 0 {
		t.Fatalf("before a restore: %+v %v", r, err)
	}
	if _, err := s.svc.RecheckResults(octx, orgAdmin); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("an organization administrator read the re-check: %v", err)
	}

	// The host is lost and the keystore restored from its file and code.
	s.stopKeystore()
	if err := os.RemoveAll(s.state); err != nil {
		t.Fatal(err)
	}
	s.start()
	if _, err := s.svc.Restore(ctx, admin, keystore.ModeFile, nil, []byte(res.RecoveryCode), bytes.Clone(file)); err != nil {
		t.Fatal(err)
	}
	if got := s.audits(keystore.ActionRecheckStarted); got != "success:" {
		t.Fatalf("recheck started audit: %q", got)
	}
	r, err := s.svc.RecheckResults(ctx, admin)
	if err != nil || r.Run == nil || r.Run.Reason != "restore" || r.Run.FinishedAt != nil || counts(r) != "0/3/0/0/0" {
		t.Fatalf("right after the restore: %+v %v", r, err)
	}
	if n, err := s.svc.RecheckStep(s.ctx); err != nil || n != 3 {
		t.Fatalf("the check: %d %v", n, err)
	}
	r, _ = s.svc.RecheckResults(ctx, admin)
	if r.Run.FinishedAt == nil || counts(r) != "3/0/0/0/0" || len(r.Devices) != 3 || r.Devices[0].Fine != 1 || len(r.Devices[0].Protectors) != 0 {
		t.Fatalf("every key opens: %+v", r)
	}

	// A device's protector changed after the backup, so its escrowed key is not
	// the one it holds (here: another fingerprint), and Globex's key is wrapped
	// by a KEK version the restore did not bring back.
	s.exec(`UPDATE recovery_key_escrows SET fingerprint = '\x00112233445566778899aabbccddeeff' WHERE device_id = $1`, pc2)
	s.exec(`UPDATE keystore_org_keys SET wrapped_private = replace(wrapped_private, 'ks1.1.', 'ks1.2.') WHERE organization_id = $1`, s.globex)
	if _, err := s.svc.RecheckEscrow(octx, orgAdmin); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("an organization administrator started a re-check: %v", err)
	}
	s.step.set(admin.Actor.ID, false)
	if _, err := s.svc.RecheckEscrow(ctx, admin); !errors.Is(err, httpapi.ErrStepUpRequired) {
		t.Fatalf("a re-check without a step-up: %v", err)
	}
	s.step.set(admin.Actor.ID, true)
	if n, err := s.svc.RecheckEscrow(ctx, admin); err != nil || n != 3 {
		t.Fatalf("a re-check on request: %d %v", n, err)
	}
	if n, err := s.svc.RecheckStep(s.ctx); err != nil || n != 3 {
		t.Fatalf("the check: %d %v", n, err)
	}
	r, _ = s.svc.RecheckResults(ctx, admin)
	if counts(r) != "1/0/1/0/1" {
		t.Fatalf("one fine, one to escrow again, one lost: %+v", r)
	}
	for _, d := range r.Devices {
		want := map[string]string{"pc1": "", "pc2": keystore.CheckAgain, "pc3": keystore.CheckLost}[d.Device]
		got := ""
		if len(d.Protectors) == 1 {
			got = d.Protectors[0].Result
		}
		if got != want {
			t.Errorf("%s: %q, want %q (%+v)", d.Device, got, want, d)
		}
	}
	if got := s.audits(keystore.ActionRecheckFailed); got != "failure:,failure:" {
		t.Errorf("failed checks audited: %q", got)
	}

	// Asking the device to escrow again: only those that can be helped, only
	// for an administrator who has stepped up, and the report then waits.
	if _, err := s.svc.EscrowAgain(octx, orgAdmin, nil); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("an organization administrator asked: %v", err)
	}
	s.step.set(admin.Actor.ID, false)
	if _, err := s.svc.EscrowAgain(ctx, admin, nil); !errors.Is(err, httpapi.ErrStepUpRequired) {
		t.Fatalf("asked without a step-up: %v", err)
	}
	s.step.set(admin.Actor.ID, true)
	if n, err := s.svc.EscrowAgain(ctx, admin, &pc1); err != nil || n != 0 {
		t.Fatalf("a device that is fine was asked: %d %v", n, err)
	}
	if n, err := s.svc.EscrowAgain(ctx, admin, nil); err != nil || n != 1 {
		t.Fatalf("asked: %d %v", n, err)
	}
	if got := s.fx.state(pc2, s.prot); got != "stale" {
		t.Fatalf("the record: %q", got)
	}
	r, _ = s.svc.RecheckResults(ctx, admin)
	if counts(r) != "1/0/0/1/1" {
		t.Fatalf("waiting for the agent: %+v", r)
	}
	if got := s.audits(keystore.ActionReescrow); got != "denied:step_up_required,success:" {
		t.Errorf("asked audited: %q", got)
	}

	// The agent's next report asks for the key, and what it sends, sealed to
	// the organization's key now, is checked like any upload and is fine.
	s.later()
	dev := s.dv(pc2, s.acme, s.hq)
	if out := s.report(dev, s.vol, s.prot); len(out.Need) != 1 || out.Need[0].ProtectorID != s.prot {
		t.Fatalf("the device was not asked: %+v", out)
	}
	key, pub := s.instruction(dev)
	if ans, err := s.svc.Upload(s.ctx, dev, netip.Addr{}, s.record(dev, key, pub, s.vol, s.prot, password2)); err != nil || ans.State != agentproto.EscrowVerified {
		t.Fatalf("escrow again: %+v %v", ans, err)
	}
	r, _ = s.svc.RecheckResults(ctx, admin)
	if counts(r) != "2/0/0/0/1" {
		t.Fatalf("after the agent escrowed again: %+v", r)
	}

	// A key the computer made after the backup has no record at all: it is
	// flagged, its device listed first, and the next report asks for it.
	const later = "{AAAAAAAA-0000-0000-0000-000000000002}"
	s.later()
	first := s.dv(pc1, s.acme, s.hq)
	if out := s.report(first, s.vol, s.prot, later); len(out.Need) != 1 || out.Need[0].ProtectorID != later {
		t.Fatalf("the new key was not asked for: %+v", out)
	}
	r, _ = s.svc.RecheckResults(ctx, admin)
	if r.Missing != 1 || r.Fine != 2 || len(r.Devices) != 3 || len(r.Devices[0].Protectors) != 1 {
		t.Fatalf("a key with no record, problems listed first: %+v", r)
	}
	for _, d := range r.Devices {
		if d.Device == "pc1" && (d.Fine != 1 || len(d.Protectors) != 1 || d.Protectors[0].Result != keystore.CheckMissing || d.Protectors[0].Protector != later) {
			t.Errorf("pc1: %+v", d)
		}
	}

	// Under a dev scope the other organization's records wait, and take no
	// place in a step's batch.
	restore := devscope.Set(s.acme)
	defer restore()
	if n, err := s.svc.RecheckEscrow(ctx, admin); err != nil || n != 3 {
		t.Fatalf("a re-check on request: %d %v", n, err)
	}
	if n, err := s.svc.RecheckStep(s.ctx); err != nil || n != 2 {
		t.Fatalf("the check inside the scope: %d %v", n, err)
	}
	if r, _ = s.svc.RecheckResults(ctx, admin); r.Checking != 1 || r.Run.FinishedAt != nil {
		t.Fatalf("outside the scope is not yet checked: %+v", r)
	}
}

// TestChangeProtectionFromTheConsole: a platform administrator who has
// stepped up, and knows the current passphrase, changes how the keystore's key
// is protected; the keystore goes on opening what it wrapped; each attempt is
// audited and no audit record holds a passphrase.
func TestChangeProtectionFromTheConsole(t *testing.T) {
	s := newSetupFx(t, true)
	s.hq = s.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, s.acme)
	s.vol, s.prot = `\\?\Volume{11111111-1111-1111-1111-111111111111}\`, "{AAAAAAAA-0000-0000-0000-000000000001}"
	s.dev = s.device(s.acme, s.hq, "pc1", "windows")
	orgAdmin, octx := s.person("org-admin@example.com", rbac.RoleOrgAdmin)
	s.step.set(orgAdmin.Actor.ID, true)
	admin, ctx := s.super("root@example.com")
	if _, err := s.svc.SetUp(ctx, admin, keystore.ModePassphrase, []byte(setupPass)); err != nil {
		t.Fatal(err)
	}
	if _, err := s.svc.RecoveryFile(ctx, admin); err != nil {
		t.Fatal(err)
	}
	if _, err := s.svc.ConfirmRecovery(ctx, admin, 1); err != nil {
		t.Fatal(err)
	}
	dev := s.dv(s.dev, s.acme, s.hq)
	key, pub := s.instruction(dev)
	s.report(dev, s.vol, s.prot)
	if ans, err := s.svc.Upload(s.ctx, dev, netip.Addr{}, s.record(dev, key, pub, s.vol, s.prot, password1)); err != nil || ans.State != agentproto.EscrowVerified {
		t.Fatalf("escrow: %+v %v", ans, err)
	}

	change := func(cctx context.Context, c access.Caller, mode, pass, current string) error {
		_, err := s.svc.ChangeProtection(cctx, c, mode, []byte(pass), []byte(current))
		return err
	}
	if err := change(octx, orgAdmin, keystore.ModeFile, "", setupPass); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("an organization administrator changed it: %v", err)
	}
	s.step.set(admin.Actor.ID, false)
	if err := change(ctx, admin, keystore.ModeFile, "", setupPass); !errors.Is(err, httpapi.ErrStepUpRequired) {
		t.Fatalf("changed without a step-up: %v", err)
	}
	s.step.set(admin.Actor.ID, true)
	if kind, code, msg := kindOf(change(ctx, admin, keystore.ModeFile, "", "not the passphrase at all"), "current"); kind != apperr.KindInvalid || code == "" && msg == "" {
		t.Fatalf("a wrong current passphrase: %v %q %q", kind, code, msg)
	}
	if err := change(ctx, admin, keystore.ModeFile, "", ""); err == nil {
		t.Fatal("changed with no current passphrase")
	}
	if err := change(ctx, admin, keystore.ModePassphrase, "short", setupPass); !errors.Is(err, apperr.ErrInvalid) {
		t.Fatalf("a short new passphrase: %v", err)
	}
	if err := change(ctx, admin, keystore.ModePassphrase, secondPass, setupPass); err != nil {
		t.Fatalf("%v %v", err, func() any { e, _ := apperr.As(err); return e.Fields }())
	}
	st, err := s.svc.Platform(ctx, admin)
	if err != nil || st.State != keystore.StateUnsealed || st.Mode != keystore.ModePassphrase {
		t.Fatalf("after: %+v %v", st, err)
	}
	// The keystore still opens what it wrapped, and now across a restart with
	// the new passphrase only.
	if _, err := s.svc.RecheckEscrow(ctx, admin); err != nil {
		t.Fatal(err)
	}
	if n, err := s.svc.RecheckStep(s.ctx); err != nil || n != 1 {
		t.Fatalf("the check: %d %v", n, err)
	}
	if r, _ := s.svc.RecheckResults(ctx, admin); counts(r) != "1/0/0/0/0" {
		t.Fatalf("after the change: %+v", r)
	}
	s.restart()
	if _, err := s.svc.Unseal(ctx, admin, []byte(setupPass)); err == nil {
		t.Fatal("the old passphrase still unseals the keystore")
	}
	if _, err := s.svc.Unseal(ctx, admin, []byte(secondPass)); err != nil {
		t.Fatal(err)
	}
	if _, err := s.svc.RecheckEscrow(ctx, admin); err != nil {
		t.Fatal(err)
	}
	if n, err := s.svc.RecheckStep(s.ctx); err != nil || n != 1 {
		t.Fatalf("the check after the restart: %d %v", n, err)
	}
	if r, _ := s.svc.RecheckResults(ctx, admin); counts(r) != "1/0/0/0/0" {
		t.Fatalf("after the restart: %+v", r)
	}

	// Audited, with the mode and never a passphrase.
	if got := s.audits(keystore.ActionChangeProtection); !strings.Contains(got, "success:") || !strings.Contains(got, "denied:step_up_required") {
		t.Errorf("audit: %q", got)
	}
	if n := s.str(`SELECT count(*)::text FROM audit_log WHERE details::text LIKE '%' || $1 || '%' OR details::text LIKE '%' || $2 || '%'`, setupPass, secondPass); n != "0" {
		t.Errorf("an audit record holds a passphrase (%s)", n)
	}
}

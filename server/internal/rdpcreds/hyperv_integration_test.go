//go:build integration

package rdpcreds_test

import (
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/rdpcreds"
)

// A Hyper-V session opens a saved credential through the same checks as the gateway, a console needs the credential's flag,
// and the audit record carries the purpose and the VM's ID (ADR-0079 as amended by ADR-0104).
func TestOpenForHyperv(t *testing.T) {
	f := newFx(t)
	ann, annID := f.user("ann@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	_, bobID := f.user("bob@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	host := f.device(f.acme, f.hq, "hv1", "windows")
	cr, err := f.svc.Save(f.ctx, ann, host, save(testPassword))
	if err != nil {
		t.Fatal(err)
	}
	if cr.AllowedForVMConsole {
		t.Fatal("a credential is not allowed for consoles by default")
	}
	const vm = "0a1b2c3d-1111-4222-8333-444455556666"
	hv := func(purpose string, session uuid.UUID) rdpcreds.HypervUse {
		return rdpcreds.HypervUse{Use: use(f, cr.ID, host, annID, session, f.acme, f.hq), Purpose: purpose, VMID: vm}
	}
	fresh := f.session(annID, "10 seconds")

	// Not marked: a console is refused, a guest RDP session (the guest device's credential) is not affected by the flag.
	if o, err := f.svc.OpenForHyperv(f.ctx, hv(rdpcreds.PurposeConsole, fresh)); !errors.Is(err, rdpcreds.ErrRefused) || o != nil {
		t.Fatalf("an unmarked credential opened a console: %v", err)
	}
	if o, err := f.svc.OpenForHyperv(f.ctx, hv(rdpcreds.PurposeGuestRDP, fresh)); err != nil || string(o.Password) != testPassword {
		t.Fatalf("guest RDP: %v", err)
	}
	if _, err := f.svc.OpenForHyperv(f.ctx, rdpcreds.HypervUse{Use: use(f, cr.ID, host, annID, fresh, f.acme, f.hq), Purpose: "ssh"}); err == nil || errors.Is(err, rdpcreds.ErrRefused) {
		t.Errorf("a use needs a known purpose: %v", err)
	}

	// Marking: the owner, with step-up; another person cannot.
	bob, _ := f.user("bob2@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	if err := f.svc.SetAllowedForVMConsole(f.ctx, bob, host, cr.ID, true); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another person marked it: %v", err)
	}
	if err := f.svc.SetAllowedForVMConsole(f.ctx, ann, host, uuid.New(), true); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("an unknown credential: %v", err)
	}
	if err := f.svc.SetAllowedForVMConsole(f.ctx, ann, host, cr.ID, true); err != nil {
		t.Fatal(err)
	}
	list, _ := f.svc.List(f.ctx, ann, host)
	if len(list) != 1 || !list[0].AllowedForVMConsole {
		t.Fatalf("list %+v", list)
	}
	o, err := f.svc.OpenForHyperv(f.ctx, hv(rdpcreds.PurposeConsole, fresh))
	if err != nil || string(o.Password) != testPassword {
		t.Fatalf("a marked credential: %v", err)
	}
	// Every other check still applies: another person's credential, no step-up.
	if _, err := f.svc.OpenForHyperv(f.ctx, rdpcreds.HypervUse{Use: use(f, cr.ID, host, bobID, f.session(bobID, "10 seconds"), f.acme, f.hq), Purpose: rdpcreds.PurposeConsole, VMID: vm}); !errors.Is(err, rdpcreds.ErrRefused) {
		t.Errorf("another person's credential: %v", err)
	}
	if _, err := f.svc.OpenForHyperv(f.ctx, hv(rdpcreds.PurposeConsole, f.session(annID, ""))); !errors.Is(err, rdpcreds.ErrRefused) {
		t.Errorf("no step-up: %v", err)
	}
	// The audit records carry the purpose and the VM, and no password.
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'rdp_credential.used' AND details->>'purpose' = 'console' AND details->>'vmId' = $1`, vm); n != 1 {
		t.Errorf("console use records: %d", n)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'rdp_credential.use_denied' AND details->>'purpose' = 'console' AND details->>'vmId' = $1`, vm); n != 3 {
		t.Errorf("denied records: %d", n)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'rdp_credential.used' AND details ? 'purpose'`); n != 2 {
		t.Errorf("use records with a purpose: %d", n)
	}
	// The gateway's own use is untouched: no purpose, no VM.
	if _, err := f.svc.OpenForSession(f.ctx, use(f, cr.ID, host, annID, fresh, f.acme, f.hq)); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'rdp_credential.used' AND NOT details ? 'purpose'`); n != 1 {
		t.Errorf("a gateway use gained a purpose: %d", n)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE details::text LIKE '%' || $1 || '%'`, strings.Split(testPassword, " ")[0]); n != 0 {
		t.Error("a password is in the audit log")
	}
	// Unmarking, audited; the console is refused again.
	if err := f.svc.SetAllowedForVMConsole(f.ctx, ann, host, cr.ID, false); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.OpenForHyperv(f.ctx, hv(rdpcreds.PurposeConsole, fresh)); !errors.Is(err, rdpcreds.ErrRefused) {
		t.Errorf("an unmarked credential: %v", err)
	}
	if got := f.actions("rdp_credential.console_"); len(got) != 2 || got[0] != "rdp_credential.console_allowed:success" || got[1] != "rdp_credential.console_disallowed:success" {
		t.Errorf("flag records: %v", got)
	}
	// A technician without the right to save credentials cannot mark one; the refusal is audited.
	techOnly, _ := f.user("ro@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	if err := f.svc.SetAllowedForVMConsole(f.ctx, techOnly, host, cr.ID, true); err == nil {
		t.Error("a read-only person marked a credential")
	}
}

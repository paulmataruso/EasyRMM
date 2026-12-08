//go:build integration

package rdpcreds_test

import (
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/rdpcreds"
)

// A guest RDP session opens the linked guest device's own saved credential, by id, under the same rules as device RDP:
// another organization's, a deleted one and one for a person without the right are refused, and nothing written to the
// audit log carries the password.
func TestOpenForHypervGuestRDP(t *testing.T) {
	f := newFx(t)
	ann, annID := f.user("ann@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	guest := f.device(f.acme, f.hq, "guest1", "windows")
	cr, err := f.svc.Save(f.ctx, ann, guest, save(testPassword))
	if err != nil {
		t.Fatal(err)
	}
	const vm = "0a1b2c3d-1111-4222-8333-444455556666"
	fresh := f.session(annID, "10 seconds")
	u := func(org, site uuid.UUID) rdpcreds.HypervUse {
		return rdpcreds.HypervUse{Use: use(f, cr.ID, guest, annID, fresh, org, site), Purpose: rdpcreds.PurposeGuestRDP, VMID: vm}
	}
	o, err := f.svc.OpenForHyperv(f.ctx, u(f.acme, f.hq))
	if err != nil || string(o.Password) != testPassword {
		t.Fatalf("own credential: %v", err)
	}
	// Another organization's grant for the same id.
	if o, err := f.svc.OpenForHyperv(f.ctx, u(f.globex, f.gh)); !errors.Is(err, rdpcreds.ErrRefused) || o != nil {
		t.Errorf("another organization: %v", err)
	}
	// A person without the right to use remote desktop.
	saved := f.principals[annID]
	f.principals[annID], _ = rbac.NewPrincipal(annID, []rbac.Assignment{{Role: rbac.RoleReadOnly, OrganizationID: f.acme}})
	if o, err := f.svc.OpenForHyperv(f.ctx, u(f.acme, f.hq)); !errors.Is(err, rdpcreds.ErrRefused) || o != nil {
		t.Errorf("no right: %v", err)
	}
	f.principals[annID] = saved
	// A deleted credential.
	if err := f.svc.Delete(f.ctx, ann, guest, cr.ID); err != nil {
		t.Fatal(err)
	}
	if o, err := f.svc.OpenForHyperv(f.ctx, u(f.acme, f.hq)); !errors.Is(err, rdpcreds.ErrRefused) || o != nil {
		t.Errorf("deleted: %v", err)
	}
	// The audit trail names the purpose and the VM, never the secret.
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'rdp_credential.used' AND details->>'purpose' = 'guest_rdp' AND details->>'vmId' = $1`, vm); n != 1 {
		t.Errorf("use records: %d", n)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE details::text LIKE '%' || $1 || '%'`, strings.Split(testPassword, " ")[0]); n != 0 {
		t.Error("a password is in the audit log")
	}
}

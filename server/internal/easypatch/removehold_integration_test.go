//go:build integration

package easypatch

import (
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// TestRemoveAndHoldWrongOrganization: an organization id that is the patching engine's own, or unknown, is not
// found: nothing is held and nothing is removed, for a super administrator too.
func TestRemoveAndHoldWrongOrganization(t *testing.T) {
	f := newFleetFixture(t)
	ctx := f.ctx
	uninstall := "/api/v1/updates/" + libc6.String() + "/uninstall"
	for name, org := range map[string]uuid.UUID{"engine id": f.epAcme, "unknown id": uuid.New()} {
		in := FleetActionInput{DeviceIDs: []uuid.UUID{f.web}, Hold: true, OrganizationID: org, Reason: "Breaks printing"}
		_, err := f.svc.RemoveUpdateFromDevices(ctx, f.admin, libc6, in)
		if e, ok := apperr.As(err); !ok || e.Kind != apperr.KindNotFound {
			t.Fatalf("%s, super administrator: want not found, got %v", name, err)
		}
		_, err = f.svc.RemoveUpdateFromDevices(ctx, f.orgAdmin, libc6, in)
		if e, ok := apperr.As(err); !ok || e.Kind != apperr.KindNotFound {
			t.Fatalf("%s, organization administrator: want not found, got %v", name, err)
		}
	}
	if n := len(f.engine.RequestsTo("POST", uninstall)); n != 0 || len(f.engine.Holds()) != 0 || len(f.audits("patch.hold")) != 0 {
		t.Fatalf("something ran: %d removals, %d holds, %d audits", n, len(f.engine.Holds()), len(f.audits("patch.hold")))
	}
	// An organization that exists but is not in the engine stops the removal too.
	lonely := f.id(`INSERT INTO organizations (name) VALUES ('Lonely') RETURNING id`)
	_, err := f.svc.RemoveUpdateFromDevices(ctx, f.admin, libc6, FleetActionInput{DeviceIDs: []uuid.UUID{f.web}, Hold: true, OrganizationID: lonely, Reason: "x"})
	wantErr(t, err, apperr.KindConflict, "easypatch_not_linked")
	if n := len(f.engine.RequestsTo("POST", uninstall)); n != 0 {
		t.Fatalf("an unlinked organization still removed: %d", n)
	}
}

//go:build integration

package tenancy_test

import (
	"context"
	"errors"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/tenancy"
)

// "Allow unencrypted Hyper-V replica" is off for every organization; org.manage turns it on, an update that leaves it out
// keeps it, and a change is audited.
func TestHypervAllowUnencryptedReplicaSetting(t *testing.T) {
	e := newEnv(t)
	ctx := context.Background()
	org, err := e.svc.CreateOrganization(ctx, e.sys, tenancy.OrganizationInput{Name: "Acme"})
	if err != nil || org.HypervAllowUnencryptedReplica {
		t.Fatalf("a new organization: %+v, %v", org, err)
	}
	on, off := true, false
	upd, err := e.svc.UpdateOrganization(ctx, e.sys, org.ID, tenancy.OrganizationInput{Name: "Acme", HypervAllowUnencryptedReplica: &on})
	if err != nil || !upd.HypervAllowUnencryptedReplica {
		t.Fatalf("turn on: %+v, %v", upd, err)
	}
	if upd, err = e.svc.UpdateOrganization(ctx, e.sys, org.ID, tenancy.OrganizationInput{Name: "Acme"}); err != nil || !upd.HypervAllowUnencryptedReplica {
		t.Fatalf("an update that leaves it out: %+v, %v", upd, err)
	}
	var logged int
	if err := e.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM audit_log WHERE action = 'organization.update' AND details->>'hypervAllowUnencryptedReplica' = 'true'`).Scan(&logged)
	}); err != nil || logged != 1 {
		t.Errorf("the change was audited %d times: %v", logged, err)
	}
	tech := caller(t, rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: org.ID})
	if _, err := e.svc.UpdateOrganization(ctx, tech, org.ID, tenancy.OrganizationInput{Name: "Acme", HypervAllowUnencryptedReplica: &off}); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("technician: %v", err)
	}
	if got, _ := e.svc.GetOrganization(ctx, e.sys, org.ID); got == nil || !got.HypervAllowUnencryptedReplica {
		t.Errorf("a refused change was kept: %+v", got)
	}
}

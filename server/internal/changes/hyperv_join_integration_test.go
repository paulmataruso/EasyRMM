//go:build integration

package changes

import (
	"context"
	"io"
	"log/slog"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The join with Hyper-V's operation records (hyperv/changejoin.go): an open operation forbids a change, an armed
// change forbids an operation, and each ends when the other's record is settled.
func TestHyperVJoin(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	d := f.device(f.hq, "HQ-1")
	hv := hyperv.New(f.db, audit.New(f.db, time.Now), nil, nil, slog.New(slog.NewTextHandler(io.Discard, nil)))
	f.svc.AddBlocker(hv.ChangeBlocker)
	hv.SetChangeGate(f.svc.Gate)
	f.svc.RegisterWrites("winmod", "hyperv.vm_move")

	op := uuid.New()
	f.exec(`INSERT INTO hyperv_operations (id, organization_id, site_id, device_id, kind, action, state)
		VALUES ($1, $2, $3, $4, 'vm_move', 'hyperv.vm_move', 'running')`, op, f.acme, f.hq, d)
	_, err := f.apply(admin, d, "linux_ssh", uuid.New(), nil)
	wantCode(t, err, hyperv.CodeOperationOpen)

	f.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now(), hold = false WHERE id = $1`, op)
	if _, err := f.apply(admin, d, "linux_ssh", uuid.New(), nil); err != nil {
		t.Fatal(err)
	}
	// The armed change forbids a Hyper-V operation, as the operation start asks under the host lock.
	err = f.db.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return f.svc.Gate(context.Background(), tx, d, "winmod", "hyperv.vm_move")
	})
	wantCode(t, err, CodeRevertPending)
	// Reads and the control actions pass.
	if err := f.db.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return f.svc.Gate(context.Background(), tx, d, "winmod", "hyperv.op_status")
	}); err != nil {
		t.Fatal(err)
	}
}

//go:build integration

package easypatch

import (
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

func TestAnAlertOpensForADeviceThatStaysWithoutItsAgent(t *testing.T) {
	f := newInstall(t)
	ctx := f.ctx
	open := func(device uuid.UUID) (n int, detail string) {
		t.Helper()
		err := f.fixture.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(ctx, `SELECT count(*), coalesce(max(detail), '') FROM alerts WHERE device_id = $1 AND kind = $2 AND status <> 'resolved'`,
				device, KindPatchingAgentMissing).Scan(&n, &detail)
		})
		if err != nil {
			t.Fatal(err)
		}
		return n, detail
	}
	judge := func(at time.Time) {
		t.Helper()
		f.svc.now = func() time.Time { return at }
		defer func() { f.svc.now = time.Now }()
		if err := f.svc.GapAlerts(ctx); err != nil {
			t.Fatal(err)
		}
	}
	start := time.Now()

	// The first pass only starts the timer; inside the grace nothing opens.
	judge(start)
	judge(start.Add(GapGrace - time.Minute))
	if n, _ := open(f.lin); n != 0 {
		t.Fatal("an alert opened inside the grace period")
	}
	// Past it, the device that lacks its agent gets one, with the check's reason.
	judge(start.Add(GapGrace + time.Minute))
	if n, detail := open(f.lin); n != 1 || !strings.Contains(detail, "automatic installs are off") {
		t.Fatalf("lin: %d %q", n, detail)
	}
	judge(start.Add(GapGrace + 2*time.Minute))
	if n, _ := open(f.lin); n != 1 {
		t.Fatalf("a second alert: %d", n)
	}
	// Not meant to have an agent, or not in a patched organization: none.
	for _, d := range []uuid.UUID{f.mac, f.discovered, f.globexDevice} {
		if n, _ := open(d); n != 0 {
			t.Errorf("an alert for a device that needs no agent: %s", d)
		}
	}
	// Once linked, it resolves and the timer is gone.
	f.exec(`INSERT INTO easypatch_devices (device_id, endpoint_id, state, linked_at) VALUES ($1, gen_random_uuid(), 'linked', now()) ON CONFLICT (device_id) DO UPDATE SET state = 'linked', reason = ''`, f.lin)
	judge(start.Add(GapGrace + 3*time.Minute))
	if n, _ := open(f.lin); n != 0 {
		t.Fatal("the alert stayed after the agent was linked")
	}
	var rows int
	if err := f.fixture.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT count(*) FROM patching_agent_gaps WHERE device_id = $1`, f.lin).Scan(&rows)
	}); err != nil || rows != 0 {
		t.Fatalf("the timer stayed: %d %v", rows, err)
	}
}

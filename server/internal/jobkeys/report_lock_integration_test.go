//go:build integration

package jobkeys

import (
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// A heartbeat transaction that has touched its device row must not wait for a
// holder of FOR KEY SHARE on it (the MeshCentral sync): the key report asks
// only FOR NO KEY UPDATE.
func TestObserveKeysDoesNotWaitForAKeyShareLock(t *testing.T) {
	f := newFixture(t)
	dev := f.device("pc")
	other, err := f.db.Pool.Begin(f.ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = other.Rollback(f.ctx) }()
	// The second connection stands in for the sync, which runs with the system scope; without it row level security hides
	// the device.
	if _, err := other.Exec(f.ctx, `SELECT set_config('easyrmm.scope_all', 'on', true)`); err != nil {
		t.Fatal(err)
	}
	err = f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(f.ctx, `UPDATE devices SET agent_last_seen_at = now() WHERE id = $1`, dev); err != nil {
			return err
		}
		var one int
		if err := other.QueryRow(f.ctx, `SELECT 1 FROM devices WHERE id = $1 FOR KEY SHARE`, dev).Scan(&one); err != nil {
			return err
		}
		if _, err := tx.Exec(f.ctx, `SET LOCAL lock_timeout = '3s'`); err != nil {
			return err
		}
		return f.ring.Observe(f.ctx, tx, Observation{Device: dev, Org: f.org, Site: f.site, Label: "pc",
			Keys: reportOf(f.ring.Newest()), SignedAt: f.now(), Build: "b1"})
	})
	if err != nil {
		t.Fatalf("Observe waited for a FOR KEY SHARE holder: %v", err)
	}
}

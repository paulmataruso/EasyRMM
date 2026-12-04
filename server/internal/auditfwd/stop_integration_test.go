//go:build integration

package auditfwd

import (
	"context"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// audit stop-forwarding turns forwarding off with nothing left to deliver,
// and records it by the system actor (ADR-0062).
func TestStopForwarding(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	cfg, err := pgx.ParseConfig(inst.SuperDSN)
	if err != nil {
		t.Fatal(err)
	}
	cfg.RuntimeParams["role"] = "easyrmm_owner"
	conn, err := pgx.ConnectConfig(ctx, cfg)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close(ctx)

	if changed, err := StopForwarding(ctx, conn); err != nil || changed {
		t.Fatalf("with forwarding not set up: changed=%v err=%v", changed, err)
	}
	if _, err := conn.Exec(ctx, `INSERT INTO syslog_destinations (name, enabled, transport, host, port, carries_audit, last_id, drain_until)
		VALUES ('Audit log', true, 'tcp', 'collector.example.com', 514, true, 5, 9)`); err != nil {
		t.Fatal(err)
	}
	if changed, err := StopForwarding(ctx, conn); err != nil || !changed {
		t.Fatalf("changed=%v err=%v", changed, err)
	}
	var enabled bool
	var drain int64
	if err := conn.QueryRow(ctx, `SELECT enabled, drain_until FROM syslog_destinations`).Scan(&enabled, &drain); err != nil {
		t.Fatal(err)
	}
	if enabled || drain != 0 {
		t.Fatalf("enabled=%v drain_until=%d", enabled, drain)
	}
	var label string
	var id, last int64
	if err := conn.QueryRow(ctx, `SELECT id, actor_label FROM audit_log WHERE action = 'syslog_destination.update' ORDER BY id DESC LIMIT 1`).Scan(&id, &label); err != nil {
		t.Fatal(err)
	}
	if err := conn.QueryRow(ctx, `SELECT last_id FROM syslog_destinations`).Scan(&last); err != nil {
		t.Fatal(err)
	}
	if label != "audit stop-forwarding" || id <= last {
		t.Fatalf("record by %q, id %d", label, id)
	}
	// Nothing is left to deliver: the record is above the position, and
	// forwarding is off with no drain.
}

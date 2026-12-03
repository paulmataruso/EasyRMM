//go:build integration

package audit_test

import (
	"context"
	"os"
	"regexp"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// Going back across ADR-0062 (docs/operations/upgrading.md): the guide's one
// psql command, run as written against a database that has the older
// release's append function, moves the sequence past the saved head and the
// clock and appends audit_log.restored through that function.
func TestTheGuidesStepForGoingBackAcrossThisADR(t *testing.T) {
	first, _ := clusters(t)
	doc, err := os.ReadFile("../../../docs/operations/upgrading.md")
	if err != nil {
		t.Fatal(err)
	}
	m := regexp.MustCompile("(?s)<<'SQL'\n(.*?)\nSQL\n").FindSubmatch(doc)
	if m == nil {
		t.Fatal("upgrading.md has no <<'SQL' block")
	}
	sql := string(m[1])

	inst := testdb.New(t)
	ctx := context.Background()
	l := audit.New(inst.DB, nil)
	conn := ownerConn(t, inst.SuperDSN)

	// The newer release ran and wrote records, and forwarded some.
	record(t, l, 3)
	if _, err := conn.Exec(ctx, `INSERT INTO syslog_destinations (name, enabled, transport, host, port, carries_audit, last_id, drain_until)
		VALUES ('Audit log', true, 'tcp', 'collector.example.com', 514, true, 7, 0)`); err != nil {
		t.Fatal(err)
	}
	saved := head(t, conn)

	// The database the older release restores: its schema has no identity
	// table, and its append takes IDs from the sequence alone. The Down part of
	// this ADR's migration is exactly that function.
	migration, err := os.ReadFile("../../migrations/00128_audit_across_restores.sql")
	if err != nil {
		t.Fatal(err)
	}
	down := string(migration[strings.Index(string(migration), "-- +goose Down"):])
	down = strings.NewReplacer("-- +goose Down", "", "-- +goose StatementBegin", "", "-- +goose StatementEnd", "").Replace(down)
	if _, err := conn.Exec(ctx, down); err != nil {
		t.Fatal(err)
	}
	// The sequence as the older release had it: behind the newer one's IDs.
	if _, err := conn.Exec(ctx, `SELECT setval('public.audit_log_id_seq', 5, true)`); err != nil {
		t.Fatal(err)
	}

	run := func(savedArg string) {
		t.Helper()
		in := strings.NewReader(sql + "\n")
		var out strings.Builder
		err := first.docker(t, in, &out, "psql", "-h", "127.0.0.1", "-p", first.port, "-U", "postgres", "-d", inst.Name,
			"-v", "ON_ERROR_STOP=1", "-v", "saved="+savedArg)
		if err != nil {
			t.Fatalf("the guide's step failed: %v\n%s", err, out.String())
		}
	}
	run(saved.String())

	var seq, newest int64
	var details map[string]any
	var label string
	if err := conn.QueryRow(ctx, `SELECT pg_sequence_last_value('public.audit_log_id_seq'::regclass)`).Scan(&seq); err != nil {
		t.Fatal(err)
	}
	if err := conn.QueryRow(ctx, `SELECT id, actor_label, details FROM audit_log WHERE action = 'audit_log.restored'`).Scan(&newest, &label, &details); err != nil {
		t.Fatal(err)
	}
	if newest <= saved.ID || seq != newest || label != "audit restored" {
		t.Fatalf("restore record %d by %q, sequence %d, saved head %d", newest, label, seq, saved.ID)
	}
	d, _ := details["discarded"].(map[string]any)
	if details["detectedBy"] != "operator" || d == nil || int64(d["lastId"].(float64)) != saved.ID || d["entryHash"] != saved.Hash {
		t.Fatalf("details %v", details)
	}
	if fw, _ := details["forwarding"].([]any); len(fw) != 1 {
		t.Fatalf("forwarding %v", details["forwarding"])
	}
	if r, _ := details["resumesAfter"].(map[string]any); r == nil || int64(r["id"].(float64)) != saved.ID {
		t.Fatalf("resumesAfter %v, want the restored head %d", details["resumesAfter"], saved.ID)
	}

	// The older release goes on: its next ID is above the discarded head.
	if _, err := conn.Exec(ctx, `SELECT easyrmm_audit_append(now(), 'system', NULL, 'older release', NULL, NULL, NULL,
		'test.after', 'x', '', 'success', NULL, '', '{}'::jsonb)`); err != nil {
		t.Fatal(err)
	}
	var next int64
	if err := conn.QueryRow(ctx, `SELECT max(id) FROM audit_log`).Scan(&next); err != nil || next <= newest {
		t.Fatalf("the next ID %d is not above the restore record %d (%v)", next, newest, err)
	}
	var bad *int64
	if err := conn.QueryRow(ctx, `SELECT first_bad_id FROM easyrmm_audit_verify(0, 1000000)`).Scan(&bad); err != nil || bad != nil {
		t.Fatalf("the chain breaks: %v %v", bad, err)
	}

	// A head with no hash, as an empty log prints it.
	run("42:none")
}

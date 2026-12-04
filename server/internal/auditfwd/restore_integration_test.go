//go:build integration

package auditfwd

import (
	"bytes"
	"context"
	"io"
	"log/slog"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// What a collector receives across a restore (ADR-0062), with real pg_dump and
// pg_restore into a second PostgreSQL cluster and a loopback collector.

type pgCluster struct {
	container, dsn, port string
}

func (c pgCluster) docker(t *testing.T, stdin io.Reader, stdout io.Writer, args ...string) {
	t.Helper()
	cmd := exec.Command("docker", append([]string{"exec", "-i", "-e", "PGPASSWORD=easyrmm-test-only", c.container}, args...)...)
	cmd.Stdin, cmd.Stdout = stdin, stdout
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		t.Fatalf("%s: %v: %s", args[0], err, stderr.String())
	}
}

func (c pgCluster) dsnFor(t *testing.T, db string) string {
	t.Helper()
	u, err := url.Parse(c.dsn)
	if err != nil {
		t.Fatal(err)
	}
	u.Path = "/" + db
	return u.String()
}

func twoClusters(t *testing.T) (first, second pgCluster) {
	t.Helper()
	d1, d2 := os.Getenv(testdb.EnvVar), os.Getenv(testdb.EnvVar+"_2")
	if d1 == "" || d2 == "" {
		t.Fatalf("%s and %s_2 must name two clusters; run `make test-db`", testdb.EnvVar, testdb.EnvVar)
	}
	names := strings.Split(os.Getenv("EASYRMM_TEST_DB_CONTAINERS"), ",")
	if len(names) != 2 {
		names = []string{"easyrmm-testdb", "easyrmm-testdb2"}
	}
	mk := func(name, dsn string) pgCluster {
		u, err := url.Parse(dsn)
		if err != nil {
			t.Fatal(err)
		}
		return pgCluster{container: name, dsn: dsn, port: u.Port()}
	}
	return mk(names[0], d1), mk(names[1], d2)
}

// restoreInto makes an empty database in c and loads the dump into it, as the
// guide does (--single-transaction), returning the owner's connection and the
// runtime role's pool.
func (c pgCluster) restoreInto(t *testing.T, name, dump string) (*pgx.Conn, *database.DB) {
	t.Helper()
	ctx := context.Background()
	admin, err := pgx.Connect(ctx, c.dsn)
	if err != nil {
		t.Fatal(err)
	}
	defer admin.Close(ctx)
	if _, err := admin.Exec(ctx, `DO $$ BEGIN
		IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'easyrmm_owner') THEN CREATE ROLE easyrmm_owner NOLOGIN; END IF;
		IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'easyrmm_app') THEN CREATE ROLE easyrmm_app NOLOGIN; END IF;
	END $$`); err != nil && !database.IsUniqueViolation(err) {
		t.Fatal(err)
	}
	if _, err := admin.Exec(ctx, "CREATE DATABASE "+name+" OWNER easyrmm_owner"); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		c2, err := pgx.Connect(context.Background(), c.dsn)
		if err != nil {
			return
		}
		defer c2.Close(context.Background())
		_, _ = c2.Exec(context.Background(), "DROP DATABASE IF EXISTS "+name+" WITH (FORCE)")
	})
	f, err := os.Open(dump)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	c.docker(t, f, io.Discard, "pg_restore", "-h", "127.0.0.1", "-p", c.port, "-U", "postgres", "-d", name, "--role=easyrmm_owner", "--single-transaction")

	dsn := c.dsnFor(t, name)
	cfg, err := pgx.ParseConfig(dsn)
	if err != nil {
		t.Fatal(err)
	}
	cfg.RuntimeParams["role"] = "easyrmm_owner"
	conn, err := pgx.ConnectConfig(ctx, cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close(context.Background()) })
	pool, err := database.Open(ctx, dsn, database.PoolOptions{MaxConns: 4, AfterConnectSQL: "SET ROLE easyrmm_app", Version: "test"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(pool.Close)
	return conn, pool
}

func (f *fixture) dump(t *testing.T, c pgCluster, db string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "backup.dump")
	out, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	defer out.Close()
	c.docker(t, nil, out, "pg_dump", "-h", "127.0.0.1", "-p", c.port, "-U", "postgres", "-Fc", db)
	return path
}

// seen is every record a collector received, in order.
type seen struct{ recs []received }

func (s *seen) take(t *testing.T, c *collector, n int) []received {
	t.Helper()
	var out []received
	for i := 0; i < n; i++ {
		out = append(out, receive(t, c))
	}
	s.recs = append(s.recs, out...)
	return out
}

func idOf(r received) int64 { return int64(r.rec["id"].(float64)) }

// noTwoHashes fails when an id arrived with two entryHashes: the alarm a
// collector's rule raises.
func (s *seen) noTwoHashes(t *testing.T) {
	t.Helper()
	hashes := map[int64]string{}
	for _, r := range s.recs {
		id, h := idOf(r), r.rec["entryHash"].(string)
		if old, ok := hashes[id]; ok && old != h {
			t.Fatalf("id %d arrived with two entry hashes: %s and %s", id, old, h)
		}
		hashes[id] = h
	}
}

func drain(t *testing.T, svc *Service) int {
	t.Helper()
	total := 0
	for {
		n, err := svc.Forward(context.Background())
		if err != nil {
			t.Fatal(err)
		}
		total += n
		if n < BatchSize {
			return total
		}
	}
}

// A collector gets copies of the records after the restored position, then the
// restore record, then new records; no id arrives with two hashes; and the
// records the collector holds between resumesAfter and the restore record are
// exactly those the lost host wrote after the backup.
func TestACollectorAcrossARestore(t *testing.T) {
	first, second := twoClusters(t)
	f := newFixture(t)
	col := newCollector(t, TCP, nil)
	var got seen

	f.update(Input{Enabled: true, Transport: TCP, Host: "127.0.0.1", Port: col.port, StartFrom: "beginning"})
	f.record(3)
	sent := int(f.count())
	if n := f.forward(); n != sent {
		t.Fatalf("forwarded %d of %d", n, sent)
	}
	got.take(t, col, sent)

	// Two records the backup holds but its forwarding position is behind.
	f.record(2)
	ids := f.ids()
	r1, r2 := ids[len(ids)-2], ids[len(ids)-1]
	dump := f.dump(t, first, dbName(t, f))

	// The lost host goes on: it forwards those two, and writes four more.
	if n := f.forward(); n != 2 {
		t.Fatalf("forwarded %d, want the two after the backup's position", n)
	}
	got.take(t, col, 2)
	f.record(4)
	if n := f.forward(); n != 4 {
		t.Fatalf("forwarded %d, want 4", n)
	}
	lost := got.take(t, col, 4)
	f.svc.closeConns()

	// The host is restored in a second cluster, and starts.
	conn, pool := second.restoreInto(t, "aud_restore_a", dump)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	rl := audit.New(pool, nil)
	svc := New(pool, rl, f.sealer, "rmm.example.com", "1.0.0", log)
	t.Cleanup(svc.closeConns)
	recordID, err := audit.CheckStart(context.Background(), conn, log)
	if err != nil || recordID == 0 {
		t.Fatalf("CheckStart: %d %v", recordID, err)
	}
	for i := 0; i < 2; i++ {
		if err := rl.Record(context.Background(), audit.Event{Actor: audit.SystemActor("test"), Action: "test.after", Outcome: audit.Success}); err != nil {
			t.Fatal(err)
		}
	}
	// Everything the log holds after the restored position.
	want := 2 + 1 + 2
	if n := drain(t, svc); n != want {
		t.Fatalf("forwarded %d after the restore, want %d", n, want)
	}
	after := got.take(t, col, want)

	// Copies, in ID order, of the two records: the same id and entryHash.
	for i, id := range []int64{r1, r2} {
		var orig received
		for _, o := range got.recs[:sent+2] {
			if idOf(o) == id {
				orig = o
			}
		}
		if idOf(after[i]) != id || after[i].rec["entryHash"] != orig.rec["entryHash"] || after[i].rec["prevHash"] != orig.rec["prevHash"] {
			t.Fatalf("copy %d: %+v, original %+v", i, after[i].rec, orig.rec)
		}
	}
	// Then the restore record, then the new records, above every id before.
	restored := after[2]
	if restored.msgID != audit.ActionRestored || idOf(restored) != recordID {
		t.Fatalf("third message %+v, want the restore record %d", restored, recordID)
	}
	details := restored.rec["details"].(map[string]any)
	resumes := details["resumesAfter"].(map[string]any)
	if int64(resumes["id"].(float64)) != r2 || details["detectedBy"] != "cluster" {
		t.Fatalf("restore details %v, want resumesAfter %d detected by cluster", details, r2)
	}
	if idOf(after[3]) <= recordID || idOf(after[4]) <= idOf(after[3]) || after[3].rec["action"] != "test.after" {
		t.Fatalf("new records %v %v", after[3].rec, after[4].rec)
	}
	for _, l := range lost {
		if idOf(l) >= recordID {
			t.Fatalf("a lost record (%d) is not below the restore record (%d)", idOf(l), recordID)
		}
	}
	// The records between resumesAfter and the restore record that the
	// collector holds are exactly the lost host's four, and a rule for them
	// finds them by range.
	var between []int64
	for _, r := range got.recs {
		if id := idOf(r); id > r2 && id < recordID && r.rec["action"] == "test.event" {
			between = append(between, id)
		}
	}
	if len(between) != len(lost) {
		t.Fatalf("%d records between resumesAfter and the restore, want the lost host's %d", len(between), len(lost))
	}
	got.noTwoHashes(t)
	col.none(t, 150*time.Millisecond)
}

// A test restore: audit stop-forwarding before the server starts, and the
// collector receives nothing.
func TestAStoppedTestRestoreSendsNothing(t *testing.T) {
	first, second := twoClusters(t)
	f := newFixture(t)
	col := newCollector(t, TCP, nil)
	f.update(Input{Enabled: true, Transport: TCP, Host: "127.0.0.1", Port: col.port, StartFrom: "beginning"})
	f.record(2)
	if n := f.forward(); n == 0 {
		t.Fatal("nothing forwarded before the backup")
	}
	var got seen
	got.take(t, col, int(f.count()))
	f.record(2)
	dump := f.dump(t, first, dbName(t, f))
	f.svc.closeConns()

	conn, pool := second.restoreInto(t, "aud_restore_b", dump)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	rl := audit.New(pool, nil)
	svc := New(pool, rl, f.sealer, "rmm.example.com", "1.0.0", log)
	t.Cleanup(svc.closeConns)

	// The guide's order: stop forwarding, then start. Stopping makes the
	// start-time check first, so the restore is recorded before it.
	if changed, err := StopForwarding(context.Background(), conn); err != nil || !changed {
		t.Fatalf("StopForwarding: %v %v", changed, err)
	}
	var restores int
	if err := conn.QueryRow(context.Background(), `SELECT count(*) FROM audit_log WHERE action = 'audit_log.restored'`).Scan(&restores); err != nil || restores != 1 {
		t.Fatalf("restore records after stopping: %d %v", restores, err)
	}
	if got, err := audit.CheckStart(context.Background(), conn, log); err != nil || got != 0 {
		t.Fatalf("the server's own check recorded again: %d %v", got, err)
	}
	if err := rl.Record(context.Background(), audit.Event{Actor: audit.SystemActor("test"), Action: "test.after", Outcome: audit.Success}); err != nil {
		t.Fatal(err)
	}
	if n, err := svc.Forward(context.Background()); err != nil || n != 0 {
		t.Fatalf("forwarded %d (%v) from a test restore", n, err)
	}
	col.none(t, 300*time.Millisecond)
	s, err := svc.Get(context.Background(), Owner{}, f.dest)
	if err != nil || s.Enabled {
		t.Fatalf("settings %+v %v", s, err)
	}
}

// A server that starts restricted holds forwarding: the copy of a database
// whose identity row is missing sends nothing until it is settled.
func TestForwardingIsHeldWhileTheLogIsRestricted(t *testing.T) {
	f := newFixture(t)
	col := newCollector(t, TCP, nil)
	f.update(Input{Enabled: true, Transport: TCP, Host: "127.0.0.1", Port: col.port, StartFrom: "beginning"})
	f.record(2)
	f.log.Restrict(audit.ReasonIdentityMissing)
	if n := f.forward(); n != 0 {
		t.Fatalf("forwarded %d while restricted", n)
	}
	col.none(t, 200*time.Millisecond)
	f.log.Lift()
	if n := f.forward(); n == 0 {
		t.Fatal("nothing forwarded after the restriction ended")
	}
}

// dbName is the fixture's database name, read from the connection.
func dbName(t *testing.T, f *fixture) string {
	t.Helper()
	var name string
	if err := f.db.ReadTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(context.Background(), `SELECT current_database()`).Scan(&name)
	}); err != nil {
		t.Fatal(err)
	}
	return name
}

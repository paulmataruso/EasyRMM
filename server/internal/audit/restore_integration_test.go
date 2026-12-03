//go:build integration

package audit_test

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// These tests run real pg_dump and pg_restore, through `docker exec` in the
// test-db containers, so that their version is the server's (ADR-0062).
// `make test-db` starts both clusters.

var quiet = slog.New(slog.NewTextHandler(io.Discard, nil))

type cluster struct {
	container string
	dsn       string
	port      string
}

func clusters(t *testing.T) (first, second cluster) {
	t.Helper()
	d1, d2 := os.Getenv(testdb.EnvVar), os.Getenv(testdb.EnvVar+"_2")
	if d1 == "" || d2 == "" {
		t.Fatalf("%s and %s_2 must name two clusters; run `make test-db`", testdb.EnvVar, testdb.EnvVar)
	}
	names := strings.Split(os.Getenv("EASYRMM_TEST_DB_CONTAINERS"), ",")
	if len(names) != 2 {
		names = []string{"easyrmm-testdb", "easyrmm-testdb2"}
	}
	mk := func(name, dsn string) cluster {
		u, err := url.Parse(dsn)
		if err != nil {
			t.Fatal(err)
		}
		return cluster{container: name, dsn: dsn, port: u.Port()}
	}
	return mk(names[0], d1), mk(names[1], d2)
}

func (c cluster) docker(t *testing.T, stdin io.Reader, stdout io.Writer, args ...string) error {
	t.Helper()
	full := append([]string{"exec", "-i", "-e", "PGPASSWORD=easyrmm-test-only", c.container}, args...)
	cmd := exec.Command("docker", full...)
	cmd.Stdin, cmd.Stdout = stdin, stdout
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("%s: %w: %s", strings.Join(args[:1], " "), err, stderr.String())
	}
	return nil
}

func (c cluster) dump(t *testing.T, db string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), db+".dump")
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err := c.docker(t, nil, f, "pg_dump", "-h", "127.0.0.1", "-p", c.port, "-U", "postgres", "-Fc", db); err != nil {
		t.Fatal(err)
	}
	return path
}

func (c cluster) restore(t *testing.T, db, dump string, extra ...string) error {
	t.Helper()
	f, err := os.Open(dump)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	args := append([]string{"pg_restore", "-h", "127.0.0.1", "-p", c.port, "-U", "postgres", "-d", db, "--role=easyrmm_owner"}, extra...)
	return c.docker(t, f, io.Discard, args...)
}

func (c cluster) dsnFor(t *testing.T, db string) string {
	t.Helper()
	u, err := url.Parse(c.dsn)
	if err != nil {
		t.Fatal(err)
	}
	u.Path = "/" + db
	return u.String()
}

// newDatabase makes an empty database owned by easyrmm_owner in c, with the
// roles, and drops it when the test ends.
func (c cluster) newDatabase(t *testing.T, name string) {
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
}

func ownerConn(t *testing.T, dsn string) *pgx.Conn {
	t.Helper()
	cfg, err := pgx.ParseConfig(dsn)
	if err != nil {
		t.Fatal(err)
	}
	cfg.RuntimeParams["role"] = "easyrmm_owner"
	conn, err := pgx.ConnectConfig(context.Background(), cfg)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = conn.Close(context.Background()) })
	return conn
}

func appPool(t *testing.T, dsn string) *database.DB {
	t.Helper()
	db, err := database.Open(context.Background(), dsn, database.PoolOptions{MaxConns: 8, AfterConnectSQL: "SET ROLE easyrmm_app", Version: "test"})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(db.Close)
	return db
}

func record(t *testing.T, l *audit.Logger, n int) {
	t.Helper()
	for i := 0; i < n; i++ {
		if err := l.Record(context.Background(), audit.Event{
			Actor: audit.SystemActor("test"), Action: "test.write", Outcome: audit.Success, Details: map[string]any{"i": i},
		}); err != nil {
			t.Fatal(err)
		}
	}
}

func head(t *testing.T, conn *pgx.Conn) audit.Head {
	t.Helper()
	h, err := audit.HeadCommand(context.Background(), conn)
	if err != nil {
		t.Fatal(err)
	}
	return h
}

func restoredCount(t *testing.T, conn *pgx.Conn) int {
	t.Helper()
	var n int
	if err := conn.QueryRow(context.Background(), `SELECT count(*) FROM audit_log WHERE action = 'audit_log.restored'`).Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func intact(t *testing.T, l *audit.Logger) audit.VerifyResult {
	t.Helper()
	res, err := l.Verify(context.Background(), 0, 1_000_000)
	if err != nil {
		t.Fatal(err)
	}
	if res.FirstBadID != nil {
		t.Fatalf("the chain breaks at %d", *res.FirstBadID)
	}
	return res
}

func TestIDsIncreaseFromTheClock(t *testing.T) {
	inst := testdb.New(t)
	l := audit.New(inst.DB, nil)
	conn := ownerConn(t, inst.SuperDSN)
	var before int64
	if err := conn.QueryRow(context.Background(), `SELECT (extract(epoch FROM clock_timestamp()) * 1000000)::bigint`).Scan(&before); err != nil {
		t.Fatal(err)
	}
	record(t, l, 5)
	rows, err := conn.Query(context.Background(), `SELECT id FROM audit_log WHERE action = 'test.write' ORDER BY id`)
	if err != nil {
		t.Fatal(err)
	}
	ids, err := pgx.CollectRows(rows, pgx.RowTo[int64])
	if err != nil || len(ids) != 5 {
		t.Fatalf("ids %v: %v", ids, err)
	}
	if ids[0] < before {
		t.Fatalf("the first ID %d is below the clock %d", ids[0], before)
	}
	for i := 1; i < len(ids); i++ {
		if ids[i] <= ids[i-1] {
			t.Fatalf("IDs do not increase: %v", ids)
		}
	}
	if n := restoredCount(t, conn); n != 0 {
		t.Fatalf("a database that was not restored recorded %d restores", n)
	}
	if id, err := audit.CheckStart(context.Background(), conn, quiet); err != nil || id != 0 {
		t.Fatalf("a database that was not restored: CheckStart = %d, %v", id, err)
	}
}

func TestConcurrentWritersGetUniqueIDsInOrder(t *testing.T) {
	inst := testdb.New(t)
	l := audit.New(inst.DB, nil)
	var wg sync.WaitGroup
	for w := 0; w < 16; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			record(t, l, 10)
		}()
	}
	wg.Wait()
	conn := ownerConn(t, inst.SuperDSN)
	var n, distinct int
	if err := conn.QueryRow(context.Background(), `SELECT count(*), count(DISTINCT id) FROM audit_log WHERE action = 'test.write'`).Scan(&n, &distinct); err != nil {
		t.Fatal(err)
	}
	if n != 160 || distinct != 160 {
		t.Fatalf("%d records, %d distinct IDs", n, distinct)
	}
	intact(t, l)
}

func TestAnIDOf2To53IsRefusedAndWritesNothing(t *testing.T) {
	inst := testdb.New(t)
	l := audit.New(inst.DB, nil)
	conn := ownerConn(t, inst.SuperDSN)
	record(t, l, 1)
	var before int
	if err := conn.QueryRow(context.Background(), `SELECT count(*) FROM audit_log`).Scan(&before); err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Exec(context.Background(), `SELECT setval('public.audit_log_id_seq', $1, true)`, int64(math.Pow(2, 53))-1); err != nil {
		t.Fatal(err)
	}
	err := l.Record(context.Background(), audit.Event{Actor: audit.SystemActor("test"), Action: "test.write", Outcome: audit.Success})
	if err == nil || !strings.Contains(err.Error(), "2^53") {
		t.Fatalf("want the 2^53 refusal, got %v", err)
	}
	var after int
	if err := conn.QueryRow(context.Background(), `SELECT count(*) FROM audit_log`).Scan(&after); err != nil || after != before {
		t.Fatalf("records %d -> %d: %v", before, after, err)
	}
}

func TestALeadOver5MinutesIsReportedOncePerDay(t *testing.T) {
	inst := testdb.New(t)
	l := audit.New(inst.DB, nil)
	conn := ownerConn(t, inst.SuperDSN)
	record(t, l, 1)
	if rec, err := l.CheckLead(context.Background(), quiet); err != nil || rec {
		t.Fatalf("no lead: recorded=%v err=%v", rec, err)
	}
	if _, err := conn.Exec(context.Background(),
		`SELECT setval('public.audit_log_id_seq', (extract(epoch FROM clock_timestamp()) * 1000000)::bigint + 600 * 1000000, true)`); err != nil {
		t.Fatal(err)
	}
	if rec, err := l.CheckLead(context.Background(), quiet); err != nil || !rec {
		t.Fatalf("a 10 minute lead: recorded=%v err=%v", rec, err)
	}
	if rec, err := l.CheckLead(context.Background(), quiet); err != nil || rec {
		t.Fatalf("the second check recorded again: %v %v", rec, err)
	}
	var n int
	if err := conn.QueryRow(context.Background(), `SELECT count(*) FROM audit_log WHERE action = 'audit_log.ids_ahead'`).Scan(&n); err != nil || n != 1 {
		t.Fatalf("%d audit_log.ids_ahead records: %v", n, err)
	}
	intact(t, l)
}

func TestTheLeadCheckRunsAtStart(t *testing.T) {
	inst := testdb.New(t)
	l := audit.New(inst.DB, nil)
	conn := ownerConn(t, inst.SuperDSN)
	if _, err := conn.Exec(context.Background(),
		`SELECT setval('public.audit_log_id_seq', (extract(epoch FROM clock_timestamp()) * 1000000)::bigint + 900 * 1000000, true)`); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		l.RunLeadCheck(ctx, quiet)
		close(done)
	}()
	deadline := time.Now().Add(20 * time.Second)
	for {
		var n int
		if err := conn.QueryRow(context.Background(), `SELECT count(*) FROM audit_log WHERE action = 'audit_log.ids_ahead'`).Scan(&n); err != nil {
			t.Fatal(err)
		}
		if n == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the start check recorded nothing")
		}
		time.Sleep(100 * time.Millisecond)
	}
	cancel()
	<-done
}

func TestLongLabelsAreCutOnARuneBoundary(t *testing.T) {
	inst := testdb.New(t)
	l := audit.New(inst.DB, nil)
	label := strings.Repeat("é", 400) // 800 bytes, over the 320 byte limit
	if err := l.Record(context.Background(), audit.Event{Actor: audit.Actor{Type: audit.ActorSystem, Label: label},
		Action: "test.write", Outcome: audit.Success}); err != nil {
		t.Fatal(err)
	}
	entries, err := l.List(context.Background(), database.System, audit.Query{ActionPrefix: "test.write"})
	if err != nil || len(entries) != 1 || len(entries[0].ActorLabel) > 320 || !strings.HasPrefix(label, entries[0].ActorLabel) {
		t.Fatalf("%v %v", entries, err)
	}
	intact(t, l)
}

func TestCommandsFailOnADeadConnection(t *testing.T) {
	inst := testdb.New(t)
	conn := ownerConn(t, inst.SuperDSN)
	_ = conn.Close(context.Background())
	ctx := context.Background()
	if _, err := audit.CheckStart(ctx, conn, quiet); err == nil {
		t.Fatal("CheckStart on a closed connection")
	}
	if _, err := audit.Restored(ctx, conn, audit.RestoredOptions{}); err == nil {
		t.Fatal("Restored on a closed connection")
	}
	if _, err := audit.HeadCommand(ctx, conn); err == nil {
		t.Fatal("HeadCommand on a closed connection")
	}
}

func TestHeadAsTheRuntimeRoleFails(t *testing.T) {
	inst := testdb.New(t)
	record(t, audit.New(inst.DB, nil), 2)
	owner := ownerConn(t, inst.SuperDSN)
	h := head(t, owner)
	if h.ID == 0 || len(h.Hash) != 64 {
		t.Fatalf("head %+v", h)
	}
	if got, err := audit.ParseHead(h.String()); err != nil || got != h {
		t.Fatalf("head does not round-trip: %v %v", got, err)
	}
	app := ownerConn(t, inst.SuperDSN)
	if _, err := app.Exec(context.Background(), "SET ROLE easyrmm_app"); err != nil {
		t.Fatal(err)
	}
	if h, err := audit.HeadCommand(context.Background(), app); err == nil {
		t.Fatalf("as the runtime role it printed %v", h)
	}
}

func TestRestoredOptions(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	l := audit.New(inst.DB, nil)
	conn := ownerConn(t, inst.SuperDSN)
	record(t, l, 3)
	h := head(t, conn)

	// With the same head as the restored one, nothing was discarded.
	cur := head(t, conn)
	if _, err := audit.Restored(ctx, conn, audit.RestoredOptions{Discarded: &cur}); err != nil {
		t.Fatal(err)
	}
	res := intact(t, l)
	if got := res.Restores[len(res.Restores)-1]; got.Discarded != "no" {
		t.Fatalf("a restore of the same head: discarded = %q", got.Discarded)
	}

	// A discarded ID a day and more ahead of the clock is refused, unless forced.
	recorded := restoredCount(t, conn)
	far := audit.Head{ID: h.ID + int64(48*time.Hour/time.Microsecond)}
	if _, err := audit.Restored(ctx, conn, audit.RestoredOptions{Discarded: &far}); err == nil || !strings.Contains(err.Error(), "--force") {
		t.Fatalf("want a refusal naming --force, got %v", err)
	}
	if n := restoredCount(t, conn); n != recorded {
		t.Fatal("a refused command wrote a record")
	}
	if _, err := audit.Restored(ctx, conn, audit.RestoredOptions{Discarded: &far, Force: true}); err != nil {
		t.Fatal(err)
	}
	// The sequence moved past the discarded ID, so the next record is above it.
	record(t, l, 1)
	if after := head(t, conn); after.ID <= far.ID {
		t.Fatalf("the next ID %d is not above the discarded %d", after.ID, far.ID)
	}
	// 2^53 is refused even with --force.
	if _, err := audit.ParseHead("9007199254740992:none"); err == nil {
		t.Fatal("2^53 parsed")
	}
	if _, err := audit.ParseHead("5:zz"); err == nil {
		t.Fatal("a bad hash parsed")
	}
	big := audit.Head{ID: audit.MaxID}
	if _, err := audit.Restored(ctx, conn, audit.RestoredOptions{Discarded: &big, Force: true}); err == nil {
		t.Fatal("2^53 accepted with --force")
	}

	// --resumes-after names an earlier record; the one after it is the first written since.
	var first, second int64
	if err := conn.QueryRow(ctx, `SELECT id FROM audit_log WHERE action = 'test.write' ORDER BY id LIMIT 1`).Scan(&first); err != nil {
		t.Fatal(err)
	}
	if err := conn.QueryRow(ctx, `SELECT min(id) FROM audit_log WHERE id > $1`, first).Scan(&second); err != nil {
		t.Fatal(err)
	}
	id, err := audit.Restored(ctx, conn, audit.RestoredOptions{ResumesAfter: &first})
	if err != nil {
		t.Fatal(err)
	}
	var d map[string]any
	if err := conn.QueryRow(ctx, `SELECT details FROM audit_log WHERE id = $1`, id).Scan(&d); err != nil {
		t.Fatal(err)
	}
	if int64(d["firstAfterId"].(float64)) != second || d["detectedBy"] != "operator" {
		t.Fatalf("details %v, want firstAfterId %d", d, second)
	}
	missing := int64(1)
	if _, err := audit.Restored(ctx, conn, audit.RestoredOptions{ResumesAfter: &missing}); err == nil {
		t.Fatal("a record that is not in the log was accepted")
	}
	intact(t, l)
}

func TestMissingIdentityRowRefusesUntilTheCommandWritesIt(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	l := audit.New(inst.DB, nil)
	conn := ownerConn(t, inst.SuperDSN)
	record(t, l, 1)
	if _, err := conn.Exec(ctx, `DELETE FROM audit_log_identity`); err != nil {
		t.Fatal(err)
	}
	err := l.Record(ctx, audit.Event{Actor: audit.SystemActor("test"), Action: "test.write", Outcome: audit.Success})
	if err == nil || !strings.Contains(err.Error(), "identity") {
		t.Fatalf("an append without an identity row: %v", err)
	}
	if _, err := audit.CheckStart(ctx, conn, quiet); !errors.Is(err, audit.ErrIdentityMissing) {
		t.Fatalf("CheckStart: %v", err)
	}
	if _, err := audit.Restored(ctx, conn, audit.RestoredOptions{}); err != nil {
		t.Fatal(err)
	}
	record(t, l, 1)
	var by string
	if err := conn.QueryRow(ctx, `SELECT details->>'detectedBy' FROM audit_log WHERE action = 'audit_log.restored'`).Scan(&by); err != nil || by != "operator" {
		t.Fatalf("detectedBy %q: %v", by, err)
	}
	intact(t, l)
}

func TestAnUnfinishedRestoreIsRefused(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	conn := ownerConn(t, inst.SuperDSN)
	if _, err := conn.Exec(ctx, `ALTER TABLE audit_log DROP CONSTRAINT audit_log_pkey`); err != nil {
		t.Fatal(err)
	}
	if _, err := audit.CheckStart(ctx, conn, quiet); !errors.Is(err, audit.ErrRestoreUnfinished) {
		t.Fatalf("CheckStart: %v", err)
	}
	if _, err := audit.Restored(ctx, conn, audit.RestoredOptions{}); !errors.Is(err, audit.ErrRestoreUnfinished) {
		t.Fatalf("Restored: %v", err)
	}
}

// A real backup, more records, a restore, and a write: the IDs after the
// restore are above every discarded one, the restore is in the chain, and
// nothing breaks it.
func TestBackupRestoreWriteCycle(t *testing.T) {
	first, second := clusters(t)
	cases := []struct {
		name       string
		detectedBy string
		// restore puts the dump back and returns the database's DSN.
		restore func(t *testing.T, inst *testdb.Instance, dump string) string
	}{
		{"into the same database, with --clean --single-transaction", "table", func(t *testing.T, inst *testdb.Instance, dump string) string {
			if err := first.restore(t, inst.Name, dump, "--clean", "--if-exists", "--single-transaction"); err != nil {
				t.Fatal(err)
			}
			return inst.SuperDSN
		}},
		{"into a new database in the same cluster", "table", func(t *testing.T, inst *testdb.Instance, dump string) string {
			name := inst.Name + "_new"
			first.newDatabase(t, name)
			if err := first.restore(t, name, dump, "--single-transaction"); err != nil {
				t.Fatal(err)
			}
			return first.dsnFor(t, name)
		}},
		{"into a second cluster", "cluster", func(t *testing.T, inst *testdb.Instance, dump string) string {
			name := inst.Name + "_new"
			second.newDatabase(t, name)
			if err := second.restore(t, name, dump, "--single-transaction"); err != nil {
				t.Fatal(err)
			}
			return second.dsnFor(t, name)
		}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ctx := context.Background()
			inst := testdb.New(t)
			l := audit.New(inst.DB, nil)
			record(t, l, 3)
			src := ownerConn(t, inst.SuperDSN)
			backedUp := head(t, src)
			dump := first.dump(t, inst.Name)

			// What the lost host wrote after the backup.
			record(t, l, 4)
			discarded := head(t, src)
			if discarded.ID <= backedUp.ID {
				t.Fatal("the test wrote nothing after the backup")
			}

			dsn := tc.restore(t, inst, dump)
			conn := ownerConn(t, dsn)
			// The pool of the same database was open before the restore.
			pool := inst.DB
			if dsn != inst.SuperDSN {
				pool = appPool(t, dsn)
			}
			rl := audit.New(pool, nil)

			// Appends are refused until the start-time check runs.
			err := rl.Record(ctx, audit.Event{Actor: audit.SystemActor("test"), Action: "test.write", Outcome: audit.Success})
			if err == nil || !strings.Contains(err.Error(), "identity") {
				t.Fatalf("an append after a restore, before the check: %v", err)
			}

			// Concurrent starts make one record.
			var wg sync.WaitGroup
			var recorded atomic.Int32
			for i := 0; i < 4; i++ {
				c := ownerConn(t, dsn)
				wg.Add(1)
				go func() {
					defer wg.Done()
					id, err := audit.CheckStart(ctx, c, quiet)
					if err != nil {
						t.Error(err)
					}
					if id != 0 {
						recorded.Add(1)
					}
				}()
			}
			wg.Wait()
			if recorded.Load() != 1 || restoredCount(t, conn) != 1 {
				t.Fatalf("concurrent checks recorded %d (%d in the log), want 1", recorded.Load(), restoredCount(t, conn))
			}

			// The record is first after the restored head, and says how it was seen.
			var d map[string]any
			var id int64
			if err := conn.QueryRow(ctx, `SELECT id, details FROM audit_log WHERE action = 'audit_log.restored'`).Scan(&id, &d); err != nil {
				t.Fatal(err)
			}
			if d["detectedBy"] != tc.detectedBy {
				t.Fatalf("detectedBy %v, want %s", d["detectedBy"], tc.detectedBy)
			}
			resumes := d["resumesAfter"].(map[string]any)
			if int64(resumes["id"].(float64)) != backedUp.ID || resumes["entryHash"] != backedUp.Hash {
				t.Fatalf("resumesAfter %v, want the backup's head %v", resumes, backedUp)
			}
			if d["firstAfterId"] != nil || d["discarded"] != nil {
				t.Fatalf("details %v", d)
			}

			// Writing continues above every discarded ID.
			record(t, rl, 2)
			if after := head(t, conn); after.ID <= discarded.ID {
				t.Fatalf("the first ID after the restore (%d) is not above the discarded head (%d)", after.ID, discarded.ID)
			}
			if id <= discarded.ID {
				t.Fatalf("the restore record's ID %d is not above the discarded head %d", id, discarded.ID)
			}
			res := intact(t, rl)
			if len(res.Restores) != 1 || res.Restores[0].ID != id || res.Restores[0].Discarded != "unknown" ||
				res.Restores[0].ResumesAfter == nil || res.Restores[0].ResumesAfter.ID != backedUp.ID {
				t.Fatalf("restores %+v", res.Restores)
			}
			// A start finds the identity matching.
			if got, err := audit.CheckStart(ctx, conn, quiet); err != nil || got != 0 {
				t.Fatalf("a second check: %d %v", got, err)
			}
		})
	}
}

// pg_restore without --single-transaction commits each step. Appends running
// through it must never put a record beneath the restored rows.
func TestAppendsDuringARestoreNeverBreakTheChain(t *testing.T) {
	first, _ := clusters(t)
	ctx := context.Background()
	inst := testdb.New(t)
	l := audit.New(inst.DB, nil)
	record(t, l, 5)
	dump := first.dump(t, inst.Name)
	record(t, l, 3)

	stop := make(chan struct{})
	var wg sync.WaitGroup
	var refused, landed atomic.Int32
	for w := 0; w < 4; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for {
				select {
				case <-stop:
					return
				default:
				}
				err := l.Record(ctx, audit.Event{Actor: audit.SystemActor("loop"), Action: "test.loop", Outcome: audit.Success})
				if err != nil {
					refused.Add(1)
				} else {
					landed.Add(1)
				}
			}
		}()
	}
	time.Sleep(200 * time.Millisecond)
	if err := first.restore(t, inst.Name, dump, "--clean", "--if-exists"); err != nil {
		t.Fatal(err)
	}
	close(stop)
	wg.Wait()
	if refused.Load() == 0 {
		t.Fatal("no append was refused during the restore")
	}

	conn := ownerConn(t, inst.SuperDSN)
	var loops int
	if err := conn.QueryRow(ctx, `SELECT count(*) FROM audit_log WHERE action = 'test.loop'`).Scan(&loops); err != nil {
		t.Fatal(err)
	}
	if loops != 0 {
		t.Fatalf("%d appends from during the restore are in the restored table", loops)
	}
	if id, err := audit.CheckStart(ctx, conn, quiet); err != nil || id == 0 {
		t.Fatalf("CheckStart after the restore: %d %v", id, err)
	}
	var nulls int
	if err := conn.QueryRow(ctx, `SELECT count(*) FROM audit_log WHERE prev_hash IS NULL`).Scan(&nulls); err != nil || nulls > 1 {
		t.Fatalf("%d records have no previous hash: %v", nulls, err)
	}
	record(t, l, 1)
	intact(t, l)
}

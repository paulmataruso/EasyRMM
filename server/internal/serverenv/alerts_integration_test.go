//go:build integration

package serverenv

import (
	"context"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// fakeNotices keeps the open notices by kind and subject.
type fakeNotices struct {
	mu   sync.Mutex
	open map[string]string // kind/subject -> detail
}

func (f *fakeNotices) RaisePlatformNotice(_ context.Context, kind, subject, _, detail string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.open == nil {
		f.open = map[string]string{}
	}
	f.open[kind+"/"+subject] = detail
	return nil
}

func (f *fakeNotices) ResolvePlatformNotice(_ context.Context, kind, subject string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	delete(f.open, kind+"/"+subject)
	return nil
}

func (f *fakeNotices) get(kind, subject string) (string, bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	d, ok := f.open[kind+"/"+subject]
	return d, ok
}

const (
	idA = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	idB = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
)

func exec(t *testing.T, db *database.DB, sql string, args ...any) {
	t.Helper()
	if err := db.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(context.Background(), sql, args...)
		return err
	}); err != nil {
		t.Fatal(err)
	}
}

// instance writes a server_instances row: started and last seen, in seconds ago.
func instance(t *testing.T, db *database.DB, id string, startedAgo, seenAgo int) {
	t.Helper()
	exec(t, db, `INSERT INTO server_instances (id, version, started_at, reloaded_at, seen_at)
		VALUES ($1, '1', now() - make_interval(secs => $2), now(), now() - make_interval(secs => $3))`, id, startedAgo, seenAgo)
}

// Two live processes that name one server ID raise the notice; it clears when
// one stops. A restart's old row, a row older than two minutes and a pair
// whose rows were not refreshed after the later start never count.
func TestSharedServerIDRaisesAndClears(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	n := &fakeNotices{}
	r := &Recorder{DB: db, Log: quiet(), ID: idA, InstanceID: "p1", Notices: n}

	instance(t, db, "p1", 600, 5)
	if err := r.CheckShared(ctx); err != nil {
		t.Fatal(err)
	}
	if _, ok := n.get(NoticeSharedID, idA); ok {
		t.Fatal("a notice for one process")
	}

	// A restart: the old process's last row, seen before the new one started.
	instance(t, db, "p0", 700, 60)
	exec(t, db, `UPDATE server_instances SET server_id = $1 WHERE id = 'p0'`, idA)
	exec(t, db, `UPDATE server_instances SET started_at = now() - interval '30 seconds' WHERE id = 'p1'`)
	exec(t, db, `UPDATE server_instances SET seen_at = now() - interval '45 seconds' WHERE id = 'p0'`)
	if err := r.CheckShared(ctx); err != nil {
		t.Fatal(err)
	}
	if _, ok := n.get(NoticeSharedID, idA); ok {
		t.Fatal("a restart's old row counted")
	}

	// A copy: a second live process, both refreshed after the later start.
	exec(t, db, `DELETE FROM server_instances WHERE id = 'p0'`)
	exec(t, db, `UPDATE server_instances SET started_at = now() - interval '600 seconds' WHERE id = 'p1'`)
	instance(t, db, "p2", 300, 3)
	exec(t, db, `UPDATE server_instances SET server_id = $1 WHERE id = 'p2'`, idA)
	if err := r.CheckShared(ctx); err != nil {
		t.Fatal(err)
	}
	if d, ok := n.get(NoticeSharedID, idA); !ok || !strings.Contains(d, FileName) {
		t.Fatalf("no notice for a copied data directory: %q %v", d, ok)
	}
	// Another server's ID is not named.
	if _, ok := n.get(NoticeSharedID, idB); ok {
		t.Fatal("a notice for another ID")
	}

	// One of them stops being seen for more than two minutes.
	exec(t, db, `UPDATE server_instances SET seen_at = now() - interval '3 minutes' WHERE id = 'p2'`)
	if err := r.CheckShared(ctx); err != nil {
		t.Fatal(err)
	}
	if _, ok := n.get(NoticeSharedID, idA); ok {
		t.Fatal("the notice stayed after the copy went away")
	}

	// Without an instance ID or notices nothing happens.
	if err := (&Recorder{DB: db, Log: quiet(), ID: idA}).CheckShared(ctx); err != nil {
		t.Fatal(err)
	}
	if err := (&Recorder{DB: db, Log: quiet(), ID: idA, Notices: n}).CheckShared(ctx); err != nil {
		t.Fatal(err)
	}
}

// Run marks its own row, so that the check sees it, and checks on its tick.
func TestRunChecksForASharedID(t *testing.T) {
	db := testdb.New(t).DB
	n := &fakeNotices{}
	instance(t, db, "p1", 600, 1)
	instance(t, db, "p2", 600, 1)
	exec(t, db, `UPDATE server_instances SET server_id = $1 WHERE id = 'p2'`, idA)
	r := &Recorder{DB: db, Log: quiet(), ID: idA, InstanceID: "p1", Notices: n, Console: "https://rmm.example.com", Check: 20 * time.Millisecond, Seen: time.Hour}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { r.Run(ctx); close(done) }()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if _, ok := n.get(NoticeSharedID, idA); ok {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	<-done
	if _, ok := n.get(NoticeSharedID, idA); !ok {
		t.Fatal("Run did not raise the shared-ID notice")
	}
}

// A start with no record, on a database that has users and no record of any
// server, raises the notice with the computers .env does not serve; a new
// install (no users) and a database with a record raise nothing.
func TestStartWithNoRecordRaisesTheNotice(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	n := &fakeNotices{}
	r := &Recorder{DB: db, Log: quiet(), ID: idA, Console: "https://rmm.example.com", Mesh: "https://mesh.example.com", Notices: n}

	if no, err := r.FirstRecord(ctx); err != nil || no {
		t.Fatalf("a new install: %v %v", no, err)
	}

	exec(t, db, `INSERT INTO users (email, display_name) VALUES ('a@example.test', 'A')`)
	exec(t, db, `INSERT INTO organizations (name) VALUES ('Acme')`)
	exec(t, db, `INSERT INTO sites (organization_id, name) SELECT id, 'HQ' FROM organizations`)
	add := func(name, origin string, seenDays int) {
		exec(t, db, `INSERT INTO devices (organization_id, site_id, name, agent_public_key, enrolled_at, agent_last_seen_at, agent_last_origin)
			SELECT o.id, s.id, $1, decode(md5(random()::text) || md5(random()::text), 'hex'), now(), now() - make_interval(days => $3), $2 FROM organizations o JOIN sites s ON s.organization_id = o.id`, name, origin, seenDays)
	}
	add("on-env", "https://RMM.example.com", 1)
	add("elsewhere", "https://old.example.net", 1)
	add("long-gone", "https://old.example.net", 40)

	if no, err := r.FirstRecord(ctx); err != nil || !no {
		t.Fatalf("an upgraded install with no record: %v %v", no, err)
	}
	if err := r.RaiseNoRecord(ctx); err != nil {
		t.Fatal(err)
	}
	d, ok := n.get(NoticeNoRecord, idA)
	if !ok || !strings.Contains(d, "elsewhere") || strings.Contains(d, "on-env") || strings.Contains(d, "long-gone") || !strings.Contains(d, "1 computer") {
		t.Fatalf("notice: %q %v", d, ok)
	}

	if err := r.Record(ctx); err != nil {
		t.Fatal(err)
	}
	if no, _ := r.FirstRecord(ctx); no {
		t.Fatal("a database with a record is a start with no record")
	}
}

// Run raises the no-record notice after its first write, once, and a failing
// write raises its own notice and clears it when the write works.
func TestRunRaisesNoRecordAndWriteFailureNotices(t *testing.T) {
	db := testdb.New(t).DB
	exec(t, db, `INSERT INTO users (email, display_name) VALUES ('a@example.test', 'A')`)
	n := &fakeNotices{}
	r := &Recorder{DB: db, Log: quiet(), ID: idA, Console: "https://rmm.example.com", Notices: n, Check: 20 * time.Millisecond}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { r.Run(ctx); close(done) }()
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if _, ok := n.get(NoticeNoRecord, idA); ok {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	<-done
	if _, ok := n.get(NoticeNoRecord, idA); !ok {
		t.Fatal("no notice for a start with no record")
	}

	// A write that fails (no console name).
	bad := &Recorder{DB: db, Log: quiet(), ID: idB, Notices: n, Retry: 20 * time.Millisecond, Check: 20 * time.Millisecond}
	ctx2, cancel2 := context.WithCancel(context.Background())
	done2 := make(chan struct{})
	go func() { bad.Run(ctx2); close(done2) }()
	deadline = time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if _, ok := n.get(NoticeRecordWrite, idB); ok {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if _, ok := n.get(NoticeRecordWrite, idB); !ok {
		t.Fatal("no notice for a record that cannot be written")
	}
	cancel2()
	<-done2
	if err := bad.resolveWriteFailed(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, ok := n.get(NoticeRecordWrite, idB); ok {
		t.Fatal("the write-failed notice stayed after a write worked")
	}
}

//go:build integration

package serverlog

import (
	"bytes"
	"context"
	"io"
	"log/slog"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

func record(t *testing.T, r *Recorder, db *database.DB) (stop func()) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { defer close(done); r.Run(ctx, db) }()
	return func() { cancel(); <-done }
}

func list(t *testing.T, s *Store, q Query) ([]Line, string) {
	t.Helper()
	if q.Limit == 0 {
		q.Limit = 100
	}
	lines, next, err := s.List(context.Background(), q)
	if err != nil {
		t.Fatal(err)
	}
	return lines, next
}

func messages(lines []Line) string {
	var m []string
	for _, l := range lines {
		m = append(m, l.Message)
	}
	return strings.Join(m, ",")
}

func TestWriteListAndPurge(t *testing.T) {
	db := testdb.New(t).DB
	s := NewStore(db)
	r := NewRecorder()
	s.Use(r)
	log := r.Wrap(slog.New(slog.NewTextHandler(io.Discard, nil)))
	// Logged before the writer runs, as lines before the database opens are.
	log.Info("starting", "version", "1")
	log.With("request_id", "r1").Info("http request", "method", "GET", "path", "/api/v1/devices", "status", 200, "duration_ms", int64(4))
	log.With("request_id", "r2").Info("http request", "method", "GET", "path", "/api/v1/missing", "status", 404, "duration_ms", int64(1))
	log.With("request_id", "r2").Warn("patching engine unreachable", "error", "dial 100%_sure")
	log.Error("it broke")
	for range batchSize {
		log.Debug("filler") // below the handler's level, so not recorded
	}
	before := time.Now()
	record(t, r, db)() // stopping writes what waits

	all, next := list(t, s, Query{})
	if next != "" || messages(all) != "it broke,patching engine unreachable,http request,http request,starting" {
		t.Fatalf("%q %q", messages(all), next)
	}
	if l := all[2]; l.Status == nil || *l.Status != 404 || l.Path != "/api/v1/missing" || l.Method != "GET" || l.RequestID != "r2" ||
		l.DurationMs == nil || *l.DurationMs != 1 || l.Level != "info" || string(l.Attrs) != `{}` {
		t.Errorf("%+v %s", l, l.Attrs)
	}
	if l := all[0]; l.Status != nil || l.Level != "error" {
		t.Errorf("%+v", l)
	}
	for name, c := range map[string]struct {
		q    Query
		want string
	}{
		"errors":   {Query{Level: LevelErrors}, "it broke"},
		"warnings": {Query{Level: LevelWarnings}, "it broke,patching engine unreachable"},
		"routine":  {Query{HideWeb: true}, "it broke,patching engine unreachable,http request,starting"},
		"request":  {Query{RequestID: "r2"}, "patching engine unreachable,http request"},
		"in attrs": {Query{Text: "100%_SURE"}, "patching engine unreachable"},
		"no wild":  {Query{Text: "1_0"}, ""},
		"in path":  {Query{Text: "v1/dev"}, "http request"},
		"from":     {Query{From: before}, ""},
		"to":       {Query{To: before, Level: LevelErrors}, "it broke"},
	} {
		if got, _ := list(t, s, c.q); messages(got) != c.want {
			t.Errorf("%s: %q, want %q", name, messages(got), c.want)
		}
	}

	page, next := list(t, s, Query{Limit: 2})
	if next == "" || messages(page) != "it broke,patching engine unreachable" {
		t.Fatalf("%q %q", messages(page), next)
	}
	rest, _ := list(t, s, Query{Limit: 3, Before: page[1].ID})
	if messages(rest) != "http request,http request,starting" {
		t.Errorf("%q", messages(rest))
	}

	// Only the newest are kept past the bound.
	if err := s.purge(context.Background(), Retention, 3); err != nil {
		t.Fatal(err)
	}
	if got, _ := list(t, s, Query{}); messages(got) != "it broke,patching engine unreachable,http request" {
		t.Errorf("after the bound: %q", messages(got))
	}
	// Nothing is old enough yet; then everything is.
	if err := s.Purge(context.Background()); err != nil {
		t.Fatal(err)
	}
	if got, _ := list(t, s, Query{}); len(got) != 3 {
		t.Errorf("removed too soon: %q", messages(got))
	}
	if err := s.purge(context.Background(), 0, MaxLines); err != nil {
		t.Fatal(err)
	}
	if got, _ := list(t, s, Query{}); len(got) != 0 {
		t.Errorf("kept past retention: %q", messages(got))
	}
	if s.Dropped().Count != 0 {
		t.Errorf("%+v", s.Dropped())
	}
}

type safeBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *safeBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *safeBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

func eventually(t *testing.T, what string, ok func() bool) {
	t.Helper()
	for end := time.Now().Add(30 * time.Second); !ok(); time.Sleep(10 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatal(what)
		}
	}
}

// A database that cannot be written keeps the lines, says so once on the
// server's own output and never in the log itself; rows the database refuses
// are dropped and counted.
func TestWritingFails(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	s := NewStore(inst.DB)
	r := NewRecorder()
	r.flush = 10 * time.Millisecond
	s.Use(r)
	var out safeBuffer
	log := r.Wrap(slog.New(slog.NewTextHandler(&out, nil)))
	exec := func(sql string) {
		t.Helper()
		if _, err := inst.DB.Pool.Exec(ctx, "RESET ROLE; SET ROLE easyrmm_owner; "+sql+"; SET ROLE easyrmm_app"); err != nil {
			t.Fatal(err)
		}
	}
	exec("ALTER TABLE server_log RENAME TO server_log_away")
	stop := record(t, r, inst.DB)
	log.Info("kept for later")
	eventually(t, "the failure was not reported", func() bool { return strings.Contains(out.String(), "writing to the database failed") })
	time.Sleep(50 * time.Millisecond)
	if n := strings.Count(out.String(), "writing to the database failed"); n != 1 {
		t.Errorf("reported %d times", n)
	}
	exec("ALTER TABLE server_log_away RENAME TO server_log")
	eventually(t, "the line was not written", func() bool { got, _ := list(t, s, Query{}); return messages(got) == "kept for later" })

	exec("ALTER TABLE server_log ADD CONSTRAINT refuse CHECK (message <> 'refused')")
	log.Info("refused")
	eventually(t, "the refused line was not counted", func() bool { return r.Dropped().Count == 1 })
	stop()

	// Stopping does not wait for a database that will not take the lines.
	exec("ALTER TABLE server_log RENAME TO server_log_away")
	log.Info("lost at exit")
	record(t, r, inst.DB)()
}

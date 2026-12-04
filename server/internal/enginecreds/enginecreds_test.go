package enginecreds

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
)

type recorder struct {
	events []audit.Event
	err    error
}

func (r *recorder) Record(_ context.Context, e audit.Event) error {
	r.events = append(r.events, e)
	return r.err
}

func setup(t *testing.T) (*Service, *recorder, string, string) {
	t.Helper()
	status, requests := t.TempDir(), t.TempDir()
	rec := &recorder{}
	return New(status, requests, rec), rec, status, requests
}

func report(t *testing.T, dir string, r Result) {
	t.Helper()
	b, _ := json.Marshal(r)
	if err := os.WriteFile(filepath.Join(dir, statusFile), b, 0o600); err != nil {
		t.Fatal(err)
	}
}

func filed(t *testing.T, dir string) map[string]any {
	t.Helper()
	es, _ := os.ReadDir(dir)
	if len(es) != 1 {
		t.Fatalf("%d entries in the requests directory", len(es))
	}
	b, _ := os.ReadFile(filepath.Join(dir, es[0].Name()))
	var m map[string]any
	if err := json.Unmarshal(b, &m); err != nil {
		t.Fatal(err)
	}
	return m
}

func TestRequestFilesAndAudits(t *testing.T) {
	s, rec, _, requests := setup(t)
	by := audit.Actor{Label: "alice"}
	id, err := s.Request(context.Background(), by, OpReplace, true, false)
	if err != nil {
		t.Fatal(err)
	}
	m := filed(t, requests)
	if m["id"] != id || m["action"] != "engine-credentials" || m["op"] != "replace" || m["statements"] != true || m["keyRing"] != false || m["by"] != "alice" {
		t.Errorf("the request: %v", m)
	}
	if len(rec.events) != 1 || rec.events[0].Action != "patching.engine_credentials_replace" || rec.events[0].TargetID != id {
		t.Errorf("audit %+v", rec.events)
	}
	if st, err := s.Status(); err != nil || !st.Available || st.Last != nil {
		t.Errorf("status %+v, %v", st, err)
	}
}

func TestRequestRules(t *testing.T) {
	s, _, status, requests := setup(t)
	ctx := context.Background()
	by := audit.Actor{Label: "a"}
	if _, err := s.Request(ctx, by, OpReplace, false, false); !errors.Is(err, ErrNothingChosen) {
		t.Errorf("nothing chosen: %v", err)
	}
	for _, op := range []string{OpRollback, OpFinish} {
		if _, err := s.Request(ctx, by, op, false, false); !errors.Is(err, ErrNothingKept) {
			t.Errorf("%s with nothing kept: %v", op, err)
		}
	}
	report(t, status, Result{ID: "x", Result: ResultReplaced, Kept: true, Started: time.Now()})
	if _, err := s.Request(ctx, by, OpReplace, true, true); !errors.Is(err, ErrNotFinished) {
		t.Errorf("replace while one is kept: %v", err)
	}
	if _, err := s.Request(ctx, by, OpFinish, false, false); err != nil {
		t.Errorf("finish: %v", err)
	}
	report(t, status, Result{ID: "y", Result: ResultRunning, Kept: true, Started: time.Now()})
	if _, err := s.Request(ctx, by, OpRollback, false, false); !errors.Is(err, ErrBusy) {
		t.Errorf("while running: %v", err)
	}
	report(t, status, Result{ID: "y", Result: ResultRunning, Kept: true, Started: time.Now().Add(-time.Hour)})
	if _, err := s.Request(ctx, by, OpRollback, false, false); err != nil {
		t.Errorf("a run that never ended blocks for ever: %v", err)
	}
	es, _ := os.ReadDir(requests)
	if len(es) != 2 {
		t.Errorf("%d requests filed", len(es))
	}
}

func TestRequestNeedsTheUpdater(t *testing.T) {
	for _, dir := range []string{"", filepath.Join(t.TempDir(), "missing")} {
		s := New(t.TempDir(), dir, nil)
		if _, err := s.Request(context.Background(), audit.Actor{}, OpReplace, true, true); !errors.Is(err, ErrUnavailable) {
			t.Errorf("%q: %v", dir, err)
		}
		if st, _ := s.Status(); st.Available {
			t.Errorf("%q: available", dir)
		}
	}
}

func TestStatusAndAuditErrors(t *testing.T) {
	s, rec, status, _ := setup(t)
	path := filepath.Join(status, statusFile)
	if err := os.WriteFile(path, []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Status(); err == nil {
		t.Error("a damaged report was read")
	}
	if _, err := s.Request(context.Background(), audit.Actor{}, OpReplace, true, false); err == nil {
		t.Error("a request was filed over a damaged report")
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(path, 0o700); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Status(); err == nil {
		t.Error("a directory was read as a report")
	}
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	rec.err = errors.New("no audit")
	if _, err := s.Request(context.Background(), audit.Actor{}, OpReplace, true, false); err == nil {
		t.Error("no error when the audit failed")
	}
}

func TestRequestIntoADirectoryThatCannotBeWritten(t *testing.T) {
	if os.Getuid() == 0 {
		t.Skip("root writes anywhere")
	}
	s, _, _, requests := setup(t)
	if err := os.Chmod(requests, 0o500); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Request(context.Background(), audit.Actor{}, OpReplace, true, false); err == nil {
		t.Error("a request was filed into a read-only directory")
	}
}

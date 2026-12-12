package logcollect

import (
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// copytruncateFixture writes a file the way nginx does between logrotate runs
// and reads it through an Audit as the collector does.
type copytruncateFixture struct {
	t    *testing.T
	path string
	a    *Audit
}

func newCopytruncateFixture(t *testing.T) *copytruncateFixture {
	path := filepath.Join(t.TempDir(), "error.log")
	return &copytruncateFixture{t: t, path: path, a: &Audit{Close: true, Label: "app:test", Parse: ParseNginxError, Files: func() ([]*os.File, error) {
		var out []*os.File
		for _, p := range AppFilePaths([]string{path}, 5) {
			f, err := os.Open(p)
			if err != nil {
				return nil, err
			}
			out = append(out, f)
		}
		return out, nil
	}}}
}

func (c *copytruncateFixture) line(n int) string {
	return fmt.Sprintf("2026/12/10 04:10:%02d [error] 1#1: *1 event number %03d, client: 10.0.0.1\n", n%60, n)
}

func (c *copytruncateFixture) append(from, to int) {
	f, err := os.OpenFile(c.path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		c.t.Fatal(err)
	}
	for i := from; i <= to; i++ {
		_, _ = f.WriteString(c.line(i))
	}
	_ = f.Close()
}

func (c *copytruncateFixture) read(cursor string, limit int) ([]string, string) {
	evs, next, err := c.a.Read(context.Background(), cursor, time.Time{}, limit)
	if err != nil {
		c.t.Fatal(err)
	}
	var m []string
	for _, e := range evs {
		m = append(m, e.Message[strings.Index(e.Message, "number ")+7:][:3])
	}
	return m, next
}

func (c *copytruncateFixture) copyAndTruncate(copyName string) {
	b, err := os.ReadFile(c.path)
	if err != nil {
		c.t.Fatal(err)
	}
	if err := os.WriteFile(copyName, b, 0o644); err != nil {
		c.t.Fatal(err)
	}
	if err := os.Truncate(c.path, 0); err != nil {
		c.t.Fatal(err)
	}
}

func numbers(from, to int) string {
	var b strings.Builder
	for i := from; i <= to; i++ {
		fmt.Fprintf(&b, "%03d", i)
	}
	return b.String()
}

func TestCopytruncateTailIsReadFromTheCopyOnceAndInOrder(t *testing.T) {
	for _, limit := range []int{1000, 3} { // the second splits the tail across reads
		c := newCopytruncateFixture(t)
		c.append(0, 5)
		var all []string
		got, cur := c.read("", limit)
		all = append(all, got...)
		c.append(6, 10) // written after the last read, before the rotation
		c.copyAndTruncate(c.path + ".1")
		c.append(11, 11) // written after the truncation (shorter than what was read)
		for range 10 {
			got, cur = c.read(cur, limit)
			all = append(all, got...)
		}
		if strings.Join(all, "") != numbers(0, 11) {
			t.Fatalf("limit %d: %v", limit, all)
		}
		// Lines after that arrive once, at the live file's offset.
		c.append(12, 13)
		got, _ = c.read(cur, limit)
		if strings.Join(got, "") != numbers(12, 13) {
			t.Fatalf("limit %d, after: %v", limit, got)
		}
	}
}

func TestCopytruncateWithoutAMatchingCopyKeepsTheOldBehaviourAndCounts(t *testing.T) {
	c := newCopytruncateFixture(t)
	c.append(0, 5)
	_, cur := c.read("", 1000)
	c.append(6, 10)
	// The copy does not start like the file: it is another file.
	if err := os.WriteFile(c.path+".1", []byte(strings.Repeat("something else entirely\n", 40)), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Truncate(c.path, 0); err != nil {
		t.Fatal(err)
	}
	c.append(11, 12)
	before := TruncationsLost()
	got, _ := c.read(cur, 1000)
	if strings.Join(got, "") != numbers(11, 12) {
		t.Fatalf("no match: %v", got)
	}
	if TruncationsLost() != before+1 {
		t.Fatal("the loss was not counted")
	}
}

func fakeJournal(out string) func(context.Context, string, ...string) (io.ReadCloser, func() error, error) {
	return func(context.Context, string, ...string) (io.ReadCloser, func() error, error) {
		return io.NopCloser(strings.NewReader(out)), func() error { return nil }, nil
	}
}

func TestPresenceAndLogfmtLevelMakeDockerDetectableAtInfo(t *testing.T) {
	spool := t.TempDir()
	if _, err := WriteApps(spool, Apps{Found: []Found{{Source: "linux.docker", Units: []string{"docker.service"}}}}); err != nil {
		t.Fatal(err)
	}
	// dockerd's lines are all priority 6 (info) in the journal.
	info := `{"__CURSOR":"c1","__REALTIME_TIMESTAMP":"1765339811000000","PRIORITY":"6","MESSAGE":"Daemon has completed initialization","_SYSTEMD_UNIT":"docker.service","SYSLOG_IDENTIFIER":"dockerd"}`
	errLine := `{"__CURSOR":"c2","__REALTIME_TIMESTAMP":"1765339812000000","PRIORITY":"6","MESSAGE":"time=\"2026-12-10T04:10:11Z\" level=error msg=\"failed to start\"","_SYSTEMD_UNIT":"docker.service","SYSLOG_IDENTIFIER":"dockerd"}`
	s := &AppSet{Spool: spool, OS: "linux"}
	var kept []string
	for _, r := range s.Readers(nil) {
		if j, ok := r.(*Journal); ok {
			j.Run = fakeJournal(info + "\n" + errLine + "\n")
		}
		evs, _, err := r.Read(context.Background(), "", time.Time{}, 100)
		if err != nil {
			t.Fatal(err)
		}
		for _, e := range evs {
			if KeepEvent(e) {
				kept = append(kept, e.Source+"|"+e.ID+"|"+e.Level)
			}
		}
	}
	// The presence event, and the error-level line (priority 6 but level=error);
	// the plain info line is not shipped.
	want := []string{"linux.docker|detected|info", "linux.docker|dockerd|error"}
	if strings.Join(kept, ",") != strings.Join(want, ",") {
		t.Fatalf("kept %v, want %v", kept, want)
	}
	// Said once: with the cursor it left, nothing again.
	for _, r := range s.Readers(nil) {
		if p, ok := r.(*presence); ok {
			if evs, _, _ := p.Read(context.Background(), "1", time.Time{}, 10); len(evs) != 0 {
				t.Fatal("presence repeated")
			}
		}
	}
}

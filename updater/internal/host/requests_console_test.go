package host

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/updater/internal/fetch"
	"github.com/paulmataruso/easyrmm/updater/internal/release"
	"github.com/paulmataruso/easyrmm/updater/internal/release/releasetest"
)

// fileConsole leaves a request of the console in the requests directory.
func fileConsole(t *testing.T, h *testHost, n int, c ConsoleRequest) string {
	t.Helper()
	dir := filepath.Join(h.dataRoot, "updater", "requests")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if c.ID == "" {
		c.ID = fmt.Sprintf("00000000-0000-4000-8000-%012d", n)
	}
	b, _ := json.Marshal(c)
	path := filepath.Join(dir, c.ID+".json")
	writeFile(t, path, string(b), 0o644)
	return path
}

func readReport(t *testing.T, h *testHost) RequestReport {
	t.Helper()
	var r RequestReport
	if err := json.Unmarshal([]byte(readFile(t, h.statusDir().path(RequestFile))), &r); err != nil {
		t.Fatal(err)
	}
	return r
}

func TestConsoleUpgradeAndRollback(t *testing.T) {
	h := newTestHost(t, "v1.0.0", release.ChannelStable)
	ctx := context.Background()
	h.offer("v1.1.0", nil)
	path := fileConsole(t, h, 1, ConsoleRequest{Action: ActionUpgrade, Version: "v1.1.0", By: "alice\n"})
	if err := h.u.ProcessRequests(ctx); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); err == nil {
		t.Error("the request was not removed")
	}
	st := h.state()
	if st.Running != "v1.1.0" || st.Attempt.Result != ResultSucceeded || st.Attempt.By != "the console, for alice" {
		t.Fatalf("state %+v, attempt %+v", st, st.Attempt)
	}
	if r := readReport(t, h); r.State != RequestDone || r.Action != ActionUpgrade || r.By != "alice" {
		t.Errorf("report %+v", r)
	}
	// The list of releases is refreshed by the upgrade: v1.1.0 runs.
	rs := h.statusDir().readReleases()
	if rs == nil || len(rs.Releases) != 1 || rs.Releases[0].Relation != RelationRunning || !rs.Releases[0].Verified {
		t.Errorf("releases after the upgrade: %+v", rs)
	}

	// At most one upgrade an hour from the console.
	h.offer("v1.2.0", nil)
	fileConsole(t, h, 2, ConsoleRequest{Action: ActionUpgrade, Version: "v1.2.0", By: "alice"})
	if err := h.u.ProcessRequests(ctx); err != nil {
		t.Fatal(err)
	}
	if r := readReport(t, h); r.State != RequestRefused || !strings.Contains(r.Reason, "at most one an hour") {
		t.Errorf("report %+v", r)
	}
	if h.state().Running != "v1.1.0" {
		t.Error("an upgrade ran inside the hour")
	}

	// Rollbacks are not limited.
	fileConsole(t, h, 3, ConsoleRequest{Action: ActionRollback, By: "bob"})
	if err := h.u.ProcessRequests(ctx); err != nil {
		t.Fatal(err)
	}
	st = h.state()
	if st.Running != "v1.0.0" || st.Attempt.Action != "rollback" || st.Attempt.By != "the console, for bob" {
		t.Errorf("state %+v, attempt %+v", st, st.Attempt)
	}
	if r := readReport(t, h); r.State != RequestDone {
		t.Errorf("report %+v", r)
	}
	// Nothing to roll back now: refused, with the reason.
	fileConsole(t, h, 4, ConsoleRequest{Action: ActionRollback, By: "bob"})
	if err := h.u.ProcessRequests(ctx); err != nil {
		t.Fatal(err)
	}
	if r := readReport(t, h); r.State != RequestRefused || !strings.Contains(r.Reason, "no confirmed upgrade") {
		t.Errorf("report %+v", r)
	}
}

func TestConsoleRequestsRefused(t *testing.T) {
	h := newTestHost(t, "v1.0.0", release.ChannelStable)
	ctx := context.Background()
	h.offer("v1.1.0", nil)
	for i, tc := range []struct {
		c    ConsoleRequest
		want string
	}{
		{ConsoleRequest{Action: ActionUpgrade, By: "a"}, "names the version"},
		{ConsoleRequest{Action: ActionUpgrade, Version: "banana", By: "a"}, "banana"},
		{ConsoleRequest{Action: ActionRollback, Version: "v1.1.0", By: "a"}, "names no version"},
		{ConsoleRequest{Action: ActionUpgrade, Version: "v1.0.0", By: "a"}, ""},
		{ConsoleRequest{Action: ActionUpgrade, Version: "v1.1.0-rc.1", By: "a"}, "does not take"},
	} {
		fileConsole(t, h, i+1, tc.c)
		if err := h.u.ProcessRequests(ctx); err != nil {
			t.Fatalf("%+v: %v", tc.c, err)
		}
		r := readReport(t, h)
		if r.State != RequestRefused || r.Reason == "" || !strings.Contains(r.Reason, tc.want) {
			t.Errorf("%+v: report %+v", tc.c, r)
		}
		if h.docker.called("compose stop") != 0 {
			t.Fatalf("%+v: something was stopped", tc.c)
		}
	}
	if h.state().Attempt != nil {
		t.Error("a refused request began an attempt")
	}
	// A version nobody published fails its check: an attempt that changed
	// nothing, shown in the status, and it does not count against the hour.
	fileConsole(t, h, 20, ConsoleRequest{Action: ActionUpgrade, Version: "v9.9.9", By: "a"})
	if err := h.u.ProcessRequests(ctx); err != nil {
		t.Fatal(err)
	}
	if a := h.state().Attempt; a == nil || a.Result != ResultFailed || a.Step != StepCheck || readReport(t, h).State != RequestDone {
		t.Errorf("attempt %+v, report %+v", a, readReport(t, h))
	}
	fileConsole(t, h, 21, ConsoleRequest{Action: ActionUpgrade, Version: "v1.1.0", By: "a"})
	if err := h.u.ProcessRequests(ctx); err != nil {
		t.Fatal(err)
	}
	if h.state().Running != "v1.1.0" {
		t.Error("the failed check counted against the hour")
	}
	// An id that is not a UUID gets no report, and the file goes.
	dir := filepath.Join(h.dataRoot, "updater", "requests")
	writeFile(t, filepath.Join(dir, "x.json"), `{"id":"../x","action":"check"}`, 0o644)
	before := readReport(t, h)
	if err := h.u.ProcessRequests(ctx); err != nil {
		t.Fatal(err)
	}
	if after := readReport(t, h); after != before {
		t.Errorf("a request without a valid id was reported: %+v", after)
	}
	if es, _ := os.ReadDir(dir); len(es) != 0 {
		t.Errorf("the directory holds %v", es)
	}
}

// A request that finds an attempt running waits for it and survives: its
// file stays until the lock is free.
func TestConsoleRequestWaitsForTheLock(t *testing.T) {
	h := newTestHost(t, "v1.0.0", release.ChannelStable)
	h.u.lockPoll = 5 * time.Millisecond
	h.offer("v1.1.0", nil)
	busy := *h.u
	unlock, err := busy.lock()
	if err != nil {
		t.Fatal(err)
	}
	path := fileConsole(t, h, 1, ConsoleRequest{Action: ActionUpgrade, Version: "v1.1.0", By: "alice"})
	done := make(chan error, 1)
	go func() { done <- h.u.ProcessRequests(context.Background()) }()
	deadline := time.Now().Add(5 * time.Second)
	for {
		if b, err := os.ReadFile(h.statusDir().path(RequestFile)); err == nil && strings.Contains(string(b), RequestWaiting) {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the request never reported that it waits")
		}
		time.Sleep(5 * time.Millisecond)
	}
	if _, err := os.Stat(path); err != nil {
		t.Errorf("the waiting request's file went: %v", err)
	}
	unlock()
	if err := <-done; err != nil {
		t.Fatal(err)
	}
	if h.state().Running != "v1.1.0" || readReport(t, h).State != RequestDone {
		t.Errorf("state %+v, report %+v", h.state(), readReport(t, h))
	}

	// Stopped while waiting: the request stays for the next run.
	h.offer("v1.2.0", nil)
	h.now = h.now.Add(2 * time.Hour)
	unlock, err = busy.lock()
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	path = fileConsole(t, h, 2, ConsoleRequest{Action: ActionUpgrade, Version: "v1.2.0", By: "alice"})
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if err := h.u.ProcessRequests(ctx); !errors.Is(err, context.DeadlineExceeded) {
		t.Errorf("stopped: %v", err)
	}
	if _, err := os.Stat(path); err != nil {
		t.Errorf("the request did not survive the stop: %v", err)
	}
}

type notedSource struct {
	fetch.Source
	notes map[string]string
	err   error
}

func (n notedSource) Notes(context.Context) (map[string]string, error) { return n.notes, n.err }

type failingSource struct {
	fetch.Source
	err error
}

func (f failingSource) Versions(context.Context) ([]release.Version, error) { return nil, f.err }

func TestReleasesList(t *testing.T) {
	h := newTestHost(t, "v1.0.0", release.ChannelStable)
	ctx := context.Background()
	h.offer("v1.0.0", nil)
	h.offer("v1.1.0", nil)
	h.offer("v1.2.0", func(_ *releasetest.Manifest, c *releasetest.Claims) {
		c.Commit = "1df9b49a5f0c1d4a7e7b1d6e3f1c8a2b9c0d1e2f"
	})
	h.offer("v1.3.0-rc.1", nil) // not on the stable channel
	long := strings.Repeat("é", maxNotesRunes+10)
	h.u.Source = notedSource{Source: h.u.Source, notes: map[string]string{"v1.1.0": "Fixes things.", "v1.2.0": long}}
	st := h.state()
	st.MarkFailed("v1.1.0")
	if err := os.MkdirAll(h.u.StateDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := st.save(h.u.StateDir); err != nil {
		t.Fatal(err)
	}
	// A check request refreshes the list.
	fileConsole(t, h, 1, ConsoleRequest{Action: ActionCheck, By: "alice"})
	if err := h.u.ProcessRequests(ctx); err != nil {
		t.Fatal(err)
	}
	if r := readReport(t, h); r.State != RequestDone {
		t.Fatalf("report %+v", r)
	}
	rs := h.statusDir().readReleases()
	if rs == nil || rs.Channel != "stable" || rs.Running != "v1.0.0" || len(rs.Releases) != 3 {
		t.Fatalf("releases %+v", rs)
	}
	// Newest first.
	a, b, c := rs.Releases[0], rs.Releases[1], rs.Releases[2]
	if a.Version != "v1.2.0" || a.Verified || a.Problem == "" || a.Relation != RelationNewer || len([]rune(a.Notes)) != maxNotesRunes+1 {
		t.Errorf("v1.2.0 %+v", a)
	}
	if b.Version != "v1.1.0" || !b.Verified || b.Commit != testCommit || b.Notes != "Fixes things." || !b.Failed || b.Kind != "release" {
		t.Errorf("v1.1.0 %+v", b)
	}
	if c.Version != "v1.0.0" || c.Relation != RelationRunning {
		t.Errorf("v1.0.0 %+v", c)
	}
	// The channel cannot be read: the list stays, with the reason.
	h.u.Source = failingSource{Source: h.u.Source, err: errors.New("no network")}
	if err := h.u.RefreshReleases(ctx); err == nil {
		t.Fatal("no error for a channel that cannot be read")
	}
	rs = h.statusDir().readReleases()
	if rs == nil || len(rs.Releases) != 3 || rs.Error != "no network" {
		t.Errorf("after a failure %+v", rs)
	}
	// ... and with nothing before it, an empty list.
	if err := os.Remove(h.statusDir().path(ReleasesFile)); err != nil {
		t.Fatal(err)
	}
	_ = h.u.RefreshReleases(ctx)
	if rs = h.statusDir().readReleases(); rs == nil || rs.Releases == nil || len(rs.Releases) != 0 || rs.Error == "" {
		t.Errorf("first failure %+v", rs)
	}
	// A check request that fails is refused with the reason.
	fileConsole(t, h, 2, ConsoleRequest{Action: ActionCheck, By: "alice"})
	if err := h.u.ProcessRequests(ctx); err != nil {
		t.Fatal(err)
	}
	if r := readReport(t, h); r.State != RequestRefused || r.Reason != "no network" {
		t.Errorf("report %+v", r)
	}
}

func TestCleanBy(t *testing.T) {
	for in, want := range map[string]string{
		"alice": "alice", "  ": "the console", "": "the console", "a\x1b[31mb\n": "a[31mb",
		strings.Repeat("x", 300): strings.Repeat("x", 100),
	} {
		if got := cleanBy(in); got != want {
			t.Errorf("cleanBy(%q) = %q, want %q", in, got, want)
		}
	}
}

// A fresh install has no status.json, and the console offers nothing without
// one: the first look at the channel writes it, and later ones leave what
// attempts wrote there alone.
func TestReleasesWriteTheFirstStatus(t *testing.T) {
	h := newTestHost(t, "v1.0.0", release.ChannelStable)
	ctx := context.Background()
	h.offer("v1.1.0", nil)
	if err := h.u.RefreshReleases(ctx); err != nil {
		t.Fatal(err)
	}
	s, err := h.statusDir().read()
	if err != nil || s.Running != "v1.0.0" || s.Channel != "stable" || s.Attempt != nil || s.Updated.IsZero() {
		t.Fatalf("status %+v, %v", s, err)
	}
	if err := h.statusDir().Write(Status{Running: "v0.9.0"}); err != nil {
		t.Fatal(err)
	}
	if err := h.u.RefreshReleases(ctx); err != nil {
		t.Fatal(err)
	}
	if s, err = h.statusDir().read(); err != nil || s.Running != "v0.9.0" {
		t.Errorf("status written over: %+v, %v", s, err)
	}
	// A channel that cannot be read still leaves the console a status.
	if err := os.Remove(h.statusDir().path(StatusFile)); err != nil {
		t.Fatal(err)
	}
	h.u.Source = failingSource{Source: h.u.Source, err: errors.New("no network")}
	if err := h.u.RefreshReleases(ctx); err == nil {
		t.Fatal("no error for a channel that cannot be read")
	}
	if _, err = h.statusDir().read(); err != nil {
		t.Errorf("no status after a failed look: %v", err)
	}
}

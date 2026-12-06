//go:build windows

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/host"
	"github.com/paulmataruso/easyrmm/agent/logcollect"
	"github.com/paulmataruso/easyrmm/agent/logconfig"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// stubLogStore is the log store's agent endpoint, kept in memory: it takes
// batches as the server does and acknowledges them, and keeps each event.
type stubLogStore struct {
	mu     sync.Mutex
	events []logblock.Event
	last   int64
	url    string
}

func newStubLogStore(t *testing.T) *stubLogStore {
	t.Helper()
	s := &stubLogStore{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var b agentproto.CollectedBatch
		if err := json.NewDecoder(r.Body).Decode(&b); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		s.mu.Lock()
		defer s.mu.Unlock()
		for _, blk := range b.Blocks {
			evs, err := logblock.Open(blk.Codec, blk.Data)
			if err != nil {
				http.Error(w, err.Error(), http.StatusBadRequest)
				return
			}
			s.events = append(s.events, evs...)
			s.last = max(s.last, blk.Seq)
		}
		_ = json.NewEncoder(w).Encode(agentproto.CollectedAck{Seq: s.last, PrioritySeq: s.last})
	}))
	t.Cleanup(srv.Close)
	s.url = srv.URL
	return s
}

// send is the uploader's SendFunc: the batch as the server takes it.
func (s *stubLogStore) send(ctx context.Context, b agentproto.CollectedBatch) (agentproto.CollectedAck, error) {
	body, _ := json.Marshal(b)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, s.url, bytes.NewReader(body))
	if err != nil {
		return agentproto.CollectedAck{}, err
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		return agentproto.CollectedAck{}, err
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		b, _ := io.ReadAll(resp.Body)
		return agentproto.CollectedAck{}, fmt.Errorf("the stub log store answered %d: %s", resp.StatusCode, b)
	}
	var ack agentproto.CollectedAck
	return ack, json.NewDecoder(resp.Body).Decode(&ack)
}

// seen counts the events by provider and event ID.
func (s *stubLogStore) seen(provider string) map[string]int {
	s.mu.Lock()
	defer s.mu.Unlock()
	out := map[string]int{}
	for _, e := range s.events {
		if e.Fields["provider"] == provider {
			out[e.ID]++
		}
	}
	return out
}

// duplicates names an event the store got twice: one source's record number
// is one event.
func (s *stubLogStore) duplicates() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	seen := map[string]bool{}
	var dup []string
	for _, e := range s.events {
		k := e.Source + "/" + e.Fields["record"]
		if seen[k] {
			dup = append(dup, k)
		}
		seen[k] = true
	}
	return dup
}

func runPS(t *testing.T, script string) string {
	t.Helper()
	out, err := exec.Command("powershell.exe", "-NoProfile", "-NonInteractive", "-Command", script).CombinedOutput() //nolint:gosec // a test's fixed script
	if err != nil {
		t.Fatalf("powershell: %v: %s", err, out)
	}
	return string(out)
}

func writeEvents(t *testing.T, from, to int) {
	t.Helper()
	runPS(t, fmt.Sprintf(`
if (-not [System.Diagnostics.EventLog]::SourceExists('EasyRMMCollectTest')) { New-EventLog -LogName Application -Source EasyRMMCollectTest }
%d..%d | ForEach-Object { Write-EventLog -LogName Application -Source EasyRMMCollectTest -EntryType Error -EventId $_ -Message "collector test $_" }`, from, to))
}

// waitUploaded uploads what the collector spooled until ok says the store has it
// all, or the time is up.
func waitUploaded(t *testing.T, up *logcollect.Uploader, d time.Duration, what string, ok func() bool) {
	t.Helper()
	deadline := time.Now().Add(d)
	for time.Now().Before(deadline) {
		if _, err := up.Once(context.Background()); err != nil {
			t.Fatalf("uploading: %v", err)
		}
		if ok() {
			return
		}
		time.Sleep(5 * time.Second)
	}
	t.Fatalf("timed out waiting for %s", what)
}

func collectorState(e *env) string {
	return e.sd.State(context.Background(), host.CollectorWindowsService)
}

// TestWindowsCollectorServiceOnARealComputer installs the collector service
// from the built program, as the agent does, writes events to a channel it
// collects and to Security, and checks that they reach a stub log store once
// each, across a restart of the service with events written while it was down;
// then that removing it leaves nothing behind (ADR-0060, slice 3). It needs an
// administrator and a computer with no agent: GitHub's Windows runner.
func TestWindowsCollectorServiceOnARealComputer(t *testing.T) {
	exe := os.Getenv("EASYRMM_TEST_COLLECTOR_EXE")
	if exe == "" {
		t.Skip("EASYRMM_TEST_COLLECTOR_EXE is not set")
	}
	e := newEnv(io.Discard, io.Discard)
	e.log = slog.New(slog.NewTextHandler(testWriter{t}, nil))
	if !e.isRoot() {
		t.Skip("needs an administrator")
	}
	bin := e.paths.Binary()
	if _, err := os.Stat(filepath.Dir(filepath.Dir(bin))); err == nil {
		t.Skip("an EasyRMM folder is in Program Files: this is not a computer for the test")
	}
	data, err := os.ReadFile(exe)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Dir(bin), 0o755); err != nil { //nolint:gosec // a program folder
		t.Fatal(err)
	}
	if err := os.WriteFile(bin, data, 0o755); err != nil { //nolint:gosec // a program
		t.Fatal(err)
	}
	// The program's folder as production has it: SYSTEM and Administrators
	// only, set by the agent's own protect function, as putProgram does. A
	// service account that is not given the folder cannot start.
	if err := host.ProtectProgram(filepath.Dir(bin)); err != nil {
		t.Fatal(err)
	}
	if out := runPS(t, `(Get-Acl -LiteralPath '`+filepath.Dir(bin)+`').Access | ForEach-Object { $_.IdentityReference.Value }`); strings.Contains(out, "Users") || strings.Contains(out, "Everyone") {
		t.Fatalf("the test's program folder is not the production one:\n%s", out)
	}
	spool := collectSpool()
	var wc windowsCollector
	t.Cleanup(func() {
		wc.off(context.Background(), e, spool)
		_ = os.RemoveAll(filepath.Dir(filepath.Dir(bin)))
		_ = os.Remove(filepath.Join(filepath.Dir(spool), "Agent", "logging.json"))
		_ = os.Remove(filepath.Join(filepath.Dir(spool), "Agent"))
		removeLeftovers(filepath.Dir(spool))
	})

	ctx := context.Background()
	store := newStubLogStore(t)
	up := &logcollect.Uploader{Spool: &logcollect.Spool{Dir: spool}, Send: store.send}

	// Install: the agent's own step, from the setting.
	wc.ensure(ctx, e, false, spool)
	if !wc.synced {
		t.Fatal("the collector service was not installed")
	}
	for i := 0; i < 60 && collectorState(e) != "running"; i++ {
		time.Sleep(time.Second)
	}
	if got := collectorState(e); got != "running" {
		t.Fatalf("the service is %s", got)
	}
	if out := runPS(t, `(Get-CimInstance Win32_Service -Filter "Name='easyrmm-collect'").StartName`); strings.TrimSpace(out) != `NT SERVICE\easyrmm-collect` {
		t.Errorf("the service runs as %q", strings.TrimSpace(out))
	}
	// The program's folder lets the collector read and execute, and nothing more.
	if out := runPS(t, `(Get-Acl -LiteralPath '`+filepath.Dir(bin)+`').Access | ForEach-Object { $_.IdentityReference.Value + ' ' + $_.FileSystemRights }`); !strings.Contains(out, `NT SERVICE\easyrmm-collect ReadAndExecute, Synchronize`) {
		t.Errorf("the program folder's access list does not grant the collector read and execute:\n%s", out)
	}
	if out := runPS(t, `wevtutil gl Security`); !strings.Contains(out, logconfig.CollectorSID()) {
		t.Errorf("Security's access list does not grant the collector:\n%s", out)
	}

	// Events written to Application (errors are kept) and the Security log's
	// own 1102, written by clearing it.
	writeEvents(t, 9001, 9010)
	runPS(t, `wevtutil cl Security`)
	waitUploaded(t, up, 4*time.Minute, "the first events", func() bool {
		got := store.seen("EasyRMMCollectTest")
		for id := 9001; id <= 9010; id++ {
			if got[fmt.Sprint(id)] == 0 {
				return false
			}
		}
		return store.seen("Microsoft-Windows-Eventlog")["1102"] > 0
	})

	// Stop it, write more while it is down, start it again: nothing lost,
	// nothing twice.
	if err := e.sd.Stop(ctx, host.CollectorWindowsService); err != nil {
		t.Fatal(err)
	}
	writeEvents(t, 9011, 9015)
	if err := e.sd.Restart(ctx, host.CollectorWindowsService); err != nil {
		t.Fatal(err)
	}
	waitUploaded(t, up, 4*time.Minute, "the events written while it was down", func() bool {
		got := store.seen("EasyRMMCollectTest")
		for id := 9011; id <= 9015; id++ {
			if got[fmt.Sprint(id)] == 0 {
				return false
			}
		}
		return true
	})
	// One more pass of the collector, to see that it does not read again.
	time.Sleep(45 * time.Second)
	if _, err := up.Once(ctx); err != nil {
		t.Fatal(err)
	}
	got := store.seen("EasyRMMCollectTest")
	for id := 9001; id <= 9015; id++ {
		if got[fmt.Sprint(id)] != 1 {
			t.Errorf("event %d reached the store %d times", id, got[fmt.Sprint(id)])
		}
	}
	if d := store.duplicates(); len(d) > 0 {
		t.Errorf("events sent twice: %v", d)
	}

	// Remove: the setting turned off.
	wc.off(ctx, e, spool)
	if got := collectorState(e); got != "not installed" {
		t.Errorf("after removing, the service is %s", got)
	}
	if _, err := os.Stat(spool); !os.IsNotExist(err) {
		t.Errorf("the spool is still there: %v", err)
	}
	if out := runPS(t, `(Get-Acl -LiteralPath '`+filepath.Dir(bin)+`').Access | ForEach-Object { $_.IdentityReference.Value }`); strings.Contains(out, "easyrmm-collect") {
		t.Errorf("the program folder still names the collector:\n%s", out)
	}
	if out := runPS(t, `wevtutil gl Security`); strings.Contains(out, logconfig.CollectorSID()) {
		t.Errorf("Security's access list still grants the collector:\n%s", out)
	}
}

type testWriter struct{ t *testing.T }

func (w testWriter) Write(p []byte) (int, error) {
	w.t.Log(strings.TrimSpace(string(p)))
	return len(p), nil
}

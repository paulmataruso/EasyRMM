//go:build integration

package hostwatchdog

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type fakeNotices struct {
	mu       sync.Mutex
	raised   map[string]string // subject -> title
	resolved []string
}

func (f *fakeNotices) RaisePlatformNotice(_ context.Context, kind, subject, title, _ string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if kind != NoticeKind {
		panic("kind " + kind)
	}
	f.raised[subject] = title
	return nil
}

func (f *fakeNotices) ResolvePlatformNotice(_ context.Context, _, subject string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.resolved = append(f.resolved, subject)
	return nil
}

type fx struct {
	t       *testing.T
	ctx     context.Context
	svc     *Service
	db      *database.DB
	notices *fakeNotices
	status  string
	reqs    string
	now     time.Time
	actor   audit.Actor
}

func newFx(t *testing.T) *fx {
	t.Helper()
	inst := testdb.New(t)
	key := make([]byte, secrets.KeySize)
	_, _ = rand.Read(key)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: key})
	if err != nil {
		t.Fatal(err)
	}
	f := &fx{t: t, ctx: context.Background(), db: inst.DB, notices: &fakeNotices{raised: map[string]string{}},
		status: t.TempDir(), reqs: t.TempDir(), now: time.Date(2026, 12, 4, 10, 0, 0, 0, time.UTC),
		actor: audit.Actor{Type: audit.ActorUser, ID: uuid.New(), Label: "admin@example.com"}}
	f.svc = New(inst.DB, audit.New(inst.DB, nil), sealer, f.notices, f.status, f.reqs, slog.New(slog.NewTextHandler(io.Discard, nil)))
	f.svc.now = func() time.Time { return f.now }
	return f
}

type hostEvent struct {
	ID       string    `json:"id"`
	At       time.Time `json:"at"`
	Kind     string    `json:"kind"`
	Severity string    `json:"severity"`
	Service  string    `json:"service,omitempty"`
	Summary  string    `json:"summary"`
	Recovery bool      `json:"recovery"`
}

// hostWrites is the watchdog on the host writing its status.
func (f *fx) hostWrites(cfg Switches, readOnly bool, events ...hostEvent) {
	f.t.Helper()
	b, _ := json.Marshal(map[string]any{"updated": f.now, "config": cfg, "readOnly": readOnly, "checksums": "on", "events": events})
	if err := os.WriteFile(filepath.Join(f.status, "watchdog.json"), b, 0o644); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fx) count(sql string, args ...any) int {
	f.t.Helper()
	var n int
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&n) }); err != nil {
		f.t.Fatal(err)
	}
	return n
}

var on = Switches{Restart: true, Reboot: true, Check: true}

func TestImportRecordsAuditsAndNotifies(t *testing.T) {
	f := newFx(t)
	restarted := hostEvent{ID: "20261204T095500Z-service_restarted-server", At: f.now.Add(-5 * time.Minute), Kind: "service_restarted", Severity: "warning", Service: "server",
		Summary: "server was unhealthy for 3 minutes and was restarted.", Recovery: true}
	ok := hostEvent{ID: "20261204T095600Z-integrity_ok-postgres", At: f.now.Add(-4 * time.Minute), Kind: "integrity_ok", Severity: "info", Service: "postgres", Summary: "passed", Recovery: true}
	old := hostEvent{ID: "20261201T000000Z-host_restarted", At: f.now.Add(-72 * time.Hour), Kind: "host_restarted", Severity: "warning", Summary: "old", Recovery: true}
	bad := hostEvent{ID: "x y", At: f.now, Kind: "Bad Kind", Severity: "warning", Summary: "never"}
	f.hostWrites(on, false, restarted, ok, old, bad)
	if err := f.svc.Import(f.ctx); err != nil {
		t.Fatal(err)
	}
	// Again: nothing twice.
	if err := f.svc.Import(f.ctx); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM host_watchdog_events`); n != 3 {
		t.Fatalf("%d events", n)
	}
	// An audit record each, done by the system, with no user.
	if n := f.count(`SELECT count(*) FROM audit_log WHERE actor_type = 'system' AND actor_label = 'host watchdog' AND actor_id IS NULL AND action LIKE 'host_watchdog.%'`); n != 3 {
		t.Errorf("%d audit records", n)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'host_watchdog.service_restarted' AND target_id = 'server' AND details->>'summary' LIKE 'server was%'`); n != 1 {
		t.Errorf("the restart's audit record: %d", n)
	}
	// A notice for the recovery that is more than information, and not for the old or the quiet.
	if len(f.notices.raised) != 1 || f.notices.raised[restarted.ID] == "" {
		t.Errorf("notices %v", f.notices.raised)
	}
	v, err := f.svc.Get(f.ctx)
	if err != nil {
		t.Fatal(err)
	}
	if !v.Available || len(v.Banner) != 1 || v.Banner[0].Kind != "service_restarted" || len(v.Events) != 3 {
		t.Fatalf("view %+v", v)
	}
	if v.Applied == nil || !v.Applied.Restart || v.Checksums != "on" {
		t.Errorf("applied %+v", v.Applied)
	}
	if err := f.svc.Acknowledge(f.ctx, f.actor); err != nil {
		t.Fatal(err)
	}
	if v, _ = f.svc.Get(f.ctx); len(v.Banner) != 0 {
		t.Errorf("banner after acknowledging: %+v", v.Banner)
	}
	if len(f.notices.resolved) == 0 {
		t.Error("the notice was not resolved")
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'host_watchdog.acknowledged' AND actor_label = 'admin@example.com'`); n != 1 {
		t.Errorf("acknowledge audit %d", n)
	}
}

func TestImportWithoutAStatusFileDoesNothing(t *testing.T) {
	f := newFx(t)
	if err := f.svc.Import(f.ctx); err != nil {
		t.Fatal(err)
	}
	v, err := f.svc.Get(f.ctx)
	if err != nil || v.Available || !v.Settings.Restart || !v.Settings.Reboot || !v.Settings.Check {
		t.Errorf("both default on: %+v %v", v, err)
	}
	if err := os.WriteFile(filepath.Join(f.status, "watchdog.json"), []byte("{not json"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.Import(f.ctx); err == nil {
		t.Error("a status that is not JSON was taken")
	}
}

func TestSettingsFileARequestAndReconcile(t *testing.T) {
	f := newFx(t)
	no := false
	steps := 0
	v, err := f.svc.Update(f.ctx, f.actor, UpdateInput{Reboot: &no}, func() error { steps++; return nil })
	if err != nil {
		t.Fatal(err)
	}
	if steps != 0 {
		t.Error("a switch asks no step-up")
	}
	if v.Settings.Reboot || !v.Settings.Restart || v.Settings.UpdatedBy != "admin@example.com" {
		t.Errorf("settings %+v", v.Settings)
	}
	entries, _ := os.ReadDir(f.reqs)
	if len(entries) != 1 {
		t.Fatalf("requests %v", entries)
	}
	b, _ := os.ReadFile(filepath.Join(f.reqs, entries[0].Name()))
	var req map[string]any
	if err := json.Unmarshal(b, &req); err != nil || req["action"] != "watchdog-config" || req["reboot"] != false || req["restart"] != true || len(b) > 1024 {
		t.Errorf("request %s", b)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'host_watchdog.settings_update' AND details->>'reboot' = 'false'`); n != 1 {
		t.Errorf("audit %d", n)
	}
	// The host still reports the old switches: reconciled, once, then not for two minutes.
	f.hostWrites(on, false)
	f.now = f.now.Add(3 * time.Minute)
	f.svc.reconcile(f.ctx)
	f.svc.reconcile(f.ctx)
	if entries, _ = os.ReadDir(f.reqs); len(entries) != 2 {
		t.Errorf("requests after reconcile: %d", len(entries))
	}
	// The host agrees: nothing more.
	f.hostWrites(Switches{Restart: true, Reboot: false, Check: true}, false)
	f.now = f.now.Add(3 * time.Minute)
	f.svc.reconcile(f.ctx)
	if entries, _ = os.ReadDir(f.reqs); len(entries) != 2 {
		t.Errorf("requests when the host agrees: %d", len(entries))
	}
}

func TestHeartbeatSetNeedsStepUpAndIsCalled(t *testing.T) {
	f := newFx(t)
	var mu sync.Mutex
	var hits []string
	status := http.StatusOK
	recv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		hits = append(hits, r.URL.Path)
		code := status
		mu.Unlock()
		w.WriteHeader(code)
	}))
	defer recv.Close()
	url := recv.URL + "/ping/secret-token"
	denied := &testStepUpError{}
	if _, err := f.svc.Update(f.ctx, f.actor, UpdateInput{HeartbeatURL: &url}, func() error { return denied }); !errors.Is(err, denied) {
		t.Fatalf("without step-up: %v", err)
	}
	if v, _ := f.svc.Get(f.ctx); v.Settings.HeartbeatConfigured {
		t.Fatal("stored without step-up")
	}
	bad := "ftp://x"
	if _, err := f.svc.Update(f.ctx, f.actor, UpdateInput{HeartbeatURL: &bad}, func() error { return nil }); err == nil {
		t.Error("a bad address was accepted")
	}
	v, err := f.svc.Update(f.ctx, f.actor, UpdateInput{HeartbeatURL: &url}, func() error { return nil })
	if err != nil {
		t.Fatal(err)
	}
	if !v.Settings.HeartbeatConfigured || strings.Contains(v.Settings.HeartbeatHost, "secret") || v.Settings.HeartbeatHost == "" {
		t.Errorf("settings %+v", v.Settings)
	}
	b, _ := json.Marshal(v)
	if strings.Contains(string(b), "secret-token") {
		t.Error("the view carries the address")
	}
	// Sealed in the database.
	if n := f.count(`SELECT count(*) FROM host_watchdog_settings WHERE heartbeat_url_sealed LIKE '%secret-token%'`); n != 0 {
		t.Error("stored in the clear")
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE details::text LIKE '%secret-token%'`); n != 0 {
		t.Error("the audit log carries the address")
	}
	f.svc.Ping(f.ctx)
	mu.Lock()
	if len(hits) != 1 || hits[0] != "/ping/secret-token" {
		t.Errorf("hits %v", hits)
	}
	status = http.StatusInternalServerError
	mu.Unlock()
	f.svc.Ping(f.ctx)
	v, _ = f.svc.Get(f.ctx)
	if v.Heartbeat.OK || !strings.Contains(v.Heartbeat.Error, "500") || strings.Contains(v.Heartbeat.Error, "secret-token") {
		t.Errorf("heartbeat %+v", v.Heartbeat)
	}
	hb, err := f.svc.TestHeartbeat(f.ctx)
	if err != nil || hb.OK {
		t.Errorf("test %+v %v", hb, err)
	}
	// Cleared: no more calls.
	empty := ""
	if _, err := f.svc.Update(f.ctx, f.actor, UpdateInput{HeartbeatURL: &empty}, func() error { return nil }); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	n := len(hits)
	mu.Unlock()
	f.svc.Ping(f.ctx)
	mu.Lock()
	defer mu.Unlock()
	if len(hits) != n {
		t.Error("called after it was cleared")
	}
	if _, err := f.svc.TestHeartbeat(f.ctx); err == nil {
		t.Error("a test without an address")
	}
}

type testStepUpError struct{}

func (*testStepUpError) Error() string { return "step up" }

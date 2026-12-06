package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/host"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// schedulerSD is a service manager that can schedule a restart.
type schedulerSD struct {
	host.Systemd
	err  error
	got  []host.Service
	seen func() // what the marker held when the restart was scheduled
}

func (s *schedulerSD) ScheduleRestart(_ context.Context, svc host.Service) error {
	s.got = append(s.got, svc)
	if s.seen != nil {
		s.seen()
	}
	return s.err
}

// restartHarness is an enrolled-looking agent with its unit installed.
func restartHarness(t *testing.T) (*harness, *schedulerSD) {
	t.Helper()
	linuxOnly(t)
	h := newHarness(t)
	if err := h.e.openStore(); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(h.e.store.Dir(), 0o700); err != nil {
		t.Fatal(err)
	}
	unit := filepath.Join(h.e.paths.Units(), h.e.paths.AgentService().Name)
	if err := os.MkdirAll(filepath.Dir(unit), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(unit, []byte("[Unit]\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	sd := &schedulerSD{Systemd: h.e.sd.(host.Systemd)}
	h.e.sd = sd
	return h, sd
}

// result is the last line of a native handler's output.
func result(t *testing.T, out string) (ok bool, code string, data map[string]any) {
	t.Helper()
	body, found := strings.CutPrefix(strings.TrimSpace(out), agentproto.NativeResultPrefix)
	if !found {
		t.Fatalf("not a result line: %q", out)
	}
	var env struct {
		OK    bool           `json:"ok"`
		Data  map[string]any `json:"data"`
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal([]byte(body), &env); err != nil {
		t.Fatal(err)
	}
	return env.OK, env.Error.Code, env.Data
}

func TestRestartAgentSchedulesThroughTheServiceManager(t *testing.T) {
	h, sd := restartHarness(t)
	marker := filepath.Join(h.e.store.Dir(), restartMarker)
	sd.seen = func() {
		if _, err := os.Stat(marker); err != nil {
			t.Errorf("the marker was not written before the restart was scheduled: %v", err)
		}
	}
	ok, code, data := result(t, h.e.restartAgent(func() bool { return false })(context.Background(), []byte(`{}`)))
	if !ok || code != "" || data["scheduled"] != true {
		t.Fatalf("ok=%v code=%q data=%v", ok, code, data)
	}
	if len(sd.got) != 1 || sd.got[0].Name != "easyrmm-agent.service" {
		t.Fatalf("scheduled %+v", sd.got)
	}
	if _, err := os.Stat(marker); err != nil {
		t.Errorf("the marker is gone: %v", err)
	}
}

func TestRestartAgentRefusesWhileUpdating(t *testing.T) {
	h, sd := restartHarness(t)
	ok, code, _ := result(t, h.e.restartAgent(func() bool { return true })(context.Background(), nil))
	if ok || code != agentproto.ReasonAgentUpdating {
		t.Fatalf("ok=%v code=%q", ok, code)
	}
	if len(sd.got) != 0 {
		t.Error("a restart was scheduled during an update")
	}
	if _, err := os.Stat(filepath.Join(h.e.store.Dir(), restartMarker)); err == nil {
		t.Error("a marker was left")
	}
}

func TestRestartAgentFailuresAreSaidAndLeaveNoMarker(t *testing.T) {
	h, sd := restartHarness(t)
	sd.err = errors.New("no timer")
	ok, code, _ := result(t, h.e.restartAgent(nil)(context.Background(), nil))
	if ok || code != "schedule_failed" {
		t.Fatalf("ok=%v code=%q", ok, code)
	}
	if _, err := os.Stat(filepath.Join(h.e.store.Dir(), restartMarker)); err == nil {
		t.Error("a marker stayed after a failed schedule")
	}

	// An agent with no service.
	h.e.sd = sd
	h.e.hasServices = func() bool { return false }
	if ok, code, _ := result(t, h.e.restartAgent(nil)(context.Background(), nil)); ok || code != "no_service" {
		t.Errorf("no services: ok=%v code=%q", ok, code)
	}
}

func TestRestartedAgentSaysItIsUpOnce(t *testing.T) {
	h, _ := restartHarness(t)
	var buf bytes.Buffer
	h.e.log = slog.New(slog.NewTextHandler(&buf, nil))
	now := time.Date(2026, 12, 5, 12, 0, 0, 0, time.UTC)
	h.e.clock = func() time.Time { return now }
	marker := filepath.Join(h.e.store.Dir(), restartMarker)
	write := func(at time.Time) {
		b, _ := json.Marshal(restartRequest{At: at})
		if err := os.WriteFile(marker, b, 0o600); err != nil {
			t.Fatal(err)
		}
	}

	h.e.reportRestarted()
	if buf.Len() != 0 {
		t.Fatalf("said something without a request: %s", buf.String())
	}
	write(now.Add(-8 * time.Second))
	h.e.reportRestarted()
	if !strings.Contains(buf.String(), "running again") {
		t.Fatalf("not said: %q", buf.String())
	}
	if _, err := os.Stat(marker); err == nil {
		t.Error("the marker stayed")
	}
	buf.Reset()
	h.e.reportRestarted()
	if buf.Len() != 0 {
		t.Error("said twice")
	}
	// An old marker has nothing to do with this start; a damaged one neither.
	write(now.Add(-time.Hour))
	h.e.reportRestarted()
	if err := os.WriteFile(marker, []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	h.e.reportRestarted()
	if buf.Len() != 0 {
		t.Errorf("said for a stale or damaged marker: %s", buf.String())
	}
	if _, err := os.Stat(marker); err == nil {
		t.Error("the damaged marker stayed")
	}
}

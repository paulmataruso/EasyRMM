package runner

import (
	"bytes"
	"context"
	"log/slog"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// report is a hardware report of one disk, named n.
func report(n string) agentproto.HardwareReport {
	return agentproto.HardwareReport{Disks: []agentproto.DiskHealth{{Name: n, State: agentproto.FactUnknown, Reason: agentproto.ReasonAsleep}}}
}

func TestHardwareTiming(t *testing.T) {
	r := newRunner(t, &server{}, nil)
	if r.HardwareFirst != 2*time.Minute || r.HardwareEvery != 30*time.Minute || r.HardwareJitter != time.Minute {
		t.Errorf("defaults %v %v %v", r.HardwareFirst, r.HardwareEvery, r.HardwareJitter)
	}
	lo, hi := time.Hour, time.Duration(0)
	for range 1000 {
		w := r.hardwareWait()
		lo, hi = min(lo, w), max(hi, w)
	}
	if lo < 30*time.Minute || hi > 31*time.Minute || hi-lo < 45*time.Second {
		t.Errorf("waits from %v to %v", lo, hi)
	}
}

// TestHardwareLoop: the first reading after HardwareFirst, then one every
// HardwareEvery and its jitter, each sent once. The loop is stopped from
// inside the fourth reading, so where it stops never depends on the
// machine's speed: that reading, cut short by the stop, is not sent.
func TestHardwareLoop(t *testing.T) {
	s := &server{}
	r := newRunner(t, s, nil)
	r.HardwareFirst, r.HardwareEvery, r.HardwareJitter = 40*time.Millisecond, 60*time.Millisecond, 20*time.Millisecond
	const readings = 4
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	var mu sync.Mutex
	var at []time.Time
	r.Hardware = func(context.Context) agentproto.HardwareReport {
		mu.Lock()
		defer mu.Unlock()
		at = append(at, time.Now())
		if len(at) == readings {
			cancel()
		}
		return report("sda")
	}
	start := time.Now()
	r.hardwareLoop(ctx)
	mu.Lock()
	defer mu.Unlock()
	if len(at) != readings || at[0].Sub(start) < r.HardwareFirst {
		t.Fatalf("%d readings, the first after %v", len(at), at[0].Sub(start))
	}
	for i := 1; i < len(at); i++ {
		if gap := at[i].Sub(at[i-1]); gap < r.HardwareEvery {
			t.Errorf("reading %d after %v", i, gap)
		}
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if len(s.hardware) != readings-1 || s.hardware[0].Disks[0].Name != "sda" {
		t.Errorf("%d readings, %d sent: %+v", len(at), len(s.hardware), s.hardware)
	}
}

// TestHardwareBesideHeartbeats: a reading that does not end holds back no
// heartbeat, and Run waits for it to end with Run's context.
func TestHardwareBesideHeartbeats(t *testing.T) {
	s := &server{status: http.StatusBadGateway, code: "x"}
	r := newRunner(t, s, nil)
	r.MinRetry, r.MaxRetry, r.HardwareFirst = 5*time.Millisecond, 5*time.Millisecond, time.Millisecond
	started := make(chan struct{})
	ended := false
	r.Hardware = func(ctx context.Context) agentproto.HardwareReport {
		close(started)
		<-ctx.Done()
		ended = true
		return report("sda")
	}
	beats := func() int { s.mu.Lock(); defer s.mu.Unlock(); return s.beats }
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error)
	go func() { done <- r.Run(ctx) }()
	<-started
	from := beats()
	for deadline := time.Now().Add(5 * time.Second); beats() < from+3; time.Sleep(5 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("%d heartbeats while the reading was out", beats()-from)
		}
	}
	cancel()
	if err := <-done; err != nil || !ended {
		t.Errorf("Run = %v, the reading ended: %v", err, ended)
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.hwRequests != 0 {
		t.Error("a reading cut short by the agent's stop was sent")
	}
}

// TestHardwareDropped: a report the server does not take is dropped, not
// queued; an older server's 404 is dropped without a warning.
func TestHardwareDropped(t *testing.T) {
	s := &server{}
	r := newRunner(t, s, nil)
	var logs bytes.Buffer
	r.Log = slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	n := 0
	r.Hardware = func(context.Context) agentproto.HardwareReport {
		n++
		return report("sd" + string(rune('a'+n)))
	}
	ctx := context.Background()

	s.hwStatus = http.StatusNotFound
	r.sendHardware(ctx)
	if strings.Contains(logs.String(), "level=WARN") || !strings.Contains(logs.String(), "does not take hardware reports") {
		t.Errorf("404: %s", logs.String())
	}
	s.hwStatus = http.StatusInternalServerError
	r.sendHardware(ctx)
	if !strings.Contains(logs.String(), "level=WARN") || !strings.Contains(logs.String(), "500") {
		t.Errorf("500: %s", logs.String())
	}
	s.hwStatus = 0
	r.sendHardware(ctx)
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.hwRequests != 3 || len(s.hardware) != 1 || s.hardware[0].Disks[0].Name != "sdd" {
		t.Errorf("%d sent, taken %+v", s.hwRequests, s.hardware)
	}
}

// TestHardwareReadNow: an answer that asks for a reading makes the loop read
// at once, though its next turn is an hour away; a second request while one
// waits is the same one.
func TestHardwareReadNow(t *testing.T) {
	s := &server{}
	r := newRunner(t, s, nil)
	r.HardwareFirst, r.HardwareEvery = time.Hour, time.Hour
	read := make(chan struct{}, 4)
	r.Hardware = func(context.Context) agentproto.HardwareReport {
		read <- struct{}{}
		return report("sda")
	}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	done := make(chan struct{})
	go func() { r.hardwareLoop(ctx); close(done) }()
	select {
	case <-read:
		t.Fatal("read before it was asked")
	case <-time.After(50 * time.Millisecond):
	}
	s.readHardware = true
	if _, err := r.beat(ctx); err != nil {
		t.Fatal(err)
	}
	select {
	case <-read:
	case <-time.After(5 * time.Second):
		t.Fatal("no reading after the request")
	}
	// The report went to the server.
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(5 * time.Millisecond) {
		s.mu.Lock()
		n := len(s.hardware)
		s.mu.Unlock()
		if n == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("%d reports sent", n)
		}
	}
	cancel()
	<-done
}

// A request that arrives while one waits is the same one, and the answer does
// not wait for the loop.
func TestReadHardwareRequestsDoNotPile(t *testing.T) {
	s := &server{readHardware: true}
	r := newRunner(t, s, nil)
	r.Hardware = func(context.Context) agentproto.HardwareReport { return report("sda") }
	for range 3 {
		if _, err := r.beat(context.Background()); err != nil {
			t.Fatal(err)
		}
	}
	if len(r.hardwareNow) != 1 {
		t.Errorf("%d requests wait, want 1", len(r.hardwareNow))
	}
}

// An agent that reads no hardware ignores the request.
func TestReadHardwareWithoutAReader(t *testing.T) {
	s := &server{readHardware: true}
	r := newRunner(t, s, nil)
	r.Hardware = nil
	if _, err := r.beat(context.Background()); err != nil {
		t.Fatal(err)
	}
	if len(r.hardwareNow) != 0 {
		t.Error("a request was kept for a reader that does not exist")
	}
}

// The BMC reader runs after each hardware reading (ADR-0098), and not when the
// agent is stopping.
func TestBMCReaderRunsAfterEachHardwareReading(t *testing.T) {
	s := &server{}
	r := newRunner(t, s, nil)
	r.Hardware = func(context.Context) agentproto.HardwareReport { return report("sda") }
	calls := 0
	r.BMC = func(context.Context) { calls++ }
	r.sendHardware(context.Background())
	r.sendHardware(context.Background())
	if calls != 2 {
		t.Errorf("the BMC reader ran %d times, want 2", calls)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	r.sendHardware(ctx)
	if calls != 2 {
		t.Error("the BMC reader ran after the agent was stopped")
	}
}

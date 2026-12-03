//go:build integration && vmproof

package quickassist_test

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	qa "github.com/paulmataruso/easyrmm/server/internal/quickassist"
)

// TestDirectSoakOnTheVM streams for QAVM_SOAK_MIN minutes (default 60) with a
// moving picture on the screen and a technician who keeps moving the mouse,
// and writes the runner's memory, CPU and handles, and the stream's rate, once
// a minute to QAVM_OUT/soak.csv.
func TestDirectSoakOnTheVM(t *testing.T) {
	minutes := 60
	if v := os.Getenv("QAVM_SOAK_MIN"); v != "" {
		minutes, _ = strconv.Atoi(v)
	}
	s := startVMSession(t, qa.EngineDirect)
	s.wait("the first picture", 40*time.Second, func() bool { return s.frames > 0 })
	s.startUI()
	s.wait("the form", 40*time.Second, func() bool { return s.frames > 20 })

	csv, err := os.Create(filepath.Join(s.out, "soak.csv"))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = csv.Close() }()
	_, _ = fmt.Fprintln(csv, "minute,runner_working_set_mb,runner_private_mb,runner_handles,runner_threads,runner_cpu_seconds,runner_cpu_percent_of_4_cores,frames_per_s,kbytes_per_s,server_heap_mb")

	type proc struct {
		WorkingSet float64 `json:"ws"`
		Private    float64 `json:"pm"`
		CPU        float64 `json:"cpu"`
		Handles    int     `json:"h"`
		Threads    int     `json:"th"`
	}
	sample := func() (p proc) {
		out := s.ssh(`powershell -NoProfile -Command "$p = Get-Process qa; [pscustomobject]@{ws=$p.WorkingSet64/1MB; pm=$p.PrivateMemorySize64/1MB; cpu=$p.CPU; h=$p.HandleCount; th=$p.Threads.Count} | ConvertTo-Json -Compress"`)
		if err := json.Unmarshal([]byte(strings.TrimSpace(out)), &p); err != nil {
			t.Logf("sample: %q: %v", out, err)
		}
		return p
	}
	prev := sample()
	s.mu.Lock()
	pf, pb := s.frames, s.bytes
	s.mu.Unlock()
	pt := time.Now()
	var first, last proc
	scale := max(100, s.hello.Monitors[0].Scale)
	for minute := 1; minute <= minutes; minute++ {
		// A technician at work: the mouse moves over the moving picture all minute.
		end := time.Now().Add(time.Minute)
		for i := 0; time.Now().Before(end); i++ {
			s.ptr("mv", (100+(i*37)%500)*scale/100, (200+(i*23)%200)*scale/100)
			time.Sleep(200 * time.Millisecond)
		}
		now := sample()
		s.mu.Lock()
		f, b, closed := s.frames, s.bytes, s.closed
		s.mu.Unlock()
		if closed != "" {
			t.Fatalf("the stream ended after %d minutes: %s", minute, closed)
		}
		dt := time.Since(pt).Seconds()
		var ms runtime.MemStats
		runtime.ReadMemStats(&ms)
		_, _ = fmt.Fprintf(csv, "%d,%.1f,%.1f,%d,%d,%.1f,%.1f,%.1f,%.1f,%.1f\n", minute, now.WorkingSet, now.Private, now.Handles, now.Threads, now.CPU,
			(now.CPU-prev.CPU)/dt*100/4, float64(f-pf)/dt, float64(b-pb)/1024/dt, float64(ms.HeapAlloc)/1048576)
		if minute == 5 {
			first = now // after warm-up
		}
		last = now
		prev, pf, pb, pt = now, f, b, time.Now()
	}
	t.Logf("SOAK %d minutes: runner working set %.1f MB at minute 5, %.1f MB at the end; handles %d then %d", minutes, first.WorkingSet, last.WorkingSet, first.Handles, last.Handles)
	if minutes >= 20 && last.WorkingSet > first.WorkingSet*1.5+20 {
		t.Errorf("the runner's memory grew from %.1f MB to %.1f MB", first.WorkingSet, last.WorkingSet)
	}
	if minutes >= 20 && last.Handles > first.Handles+200 {
		t.Errorf("the runner's handles grew from %d to %d", first.Handles, last.Handles)
	}
	s.save("soak-end.png")
	if err := s.f.svc.End(s.f.ctx, s.tech, s.sid); err != nil {
		t.Fatal(err)
	}
	time.Sleep(6 * time.Second)
	if n := s.f.count(`SELECT count(*) FROM quick_assist_sessions WHERE id = $1 AND cleanup = 'verified'`, s.sid); n != 1 {
		t.Errorf("cleanup not verified")
	}
}

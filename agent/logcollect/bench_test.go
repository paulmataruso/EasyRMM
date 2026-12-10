package logcollect

import (
	"context"
	"fmt"
	"runtime"
	"runtime/metrics"
	"strconv"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// synth is a reader that produces events as fast as it is asked to, of the
// shape a server's logs have: a message of about a hundred bytes with a few
// fields, from a source of its own.
type synth struct {
	name   string
	source string
	total  int
}

func (s *synth) Name() string { return s.name }

func (s *synth) Read(_ context.Context, cursor string, _ time.Time, limit int) ([]logblock.Event, string, error) {
	done, _ := strconv.Atoi(cursor)
	n := min(limit, s.total-done)
	if n <= 0 {
		return nil, cursor, nil
	}
	evs := make([]logblock.Event, n)
	base := time.Now().Add(-time.Hour)
	for i := range evs {
		k := done + i
		evs[i] = logblock.Event{Time: base.Add(time.Duration(k) * time.Millisecond), Source: s.source, Level: "warn", ID: strconv.Itoa(1000 + k%40),
			Message: fmt.Sprintf("connect() to 10.%d.%d.%d:8080 failed (111: Connection refused) while connecting to upstream, request %d", k%250, k%200, k%100, k),
			Fields:  map[string]string{"client": "203.0.113." + strconv.Itoa(k%250), "pid": strconv.Itoa(k % 30000), "unit": "nginx.service"}}
	}
	return evs, strconv.Itoa(done + n), nil
}

func cpuSeconds() float64 {
	// The program's own work and its garbage collection, not the idle time of
	// the processors the runtime had available.
	s := []metrics.Sample{{Name: "/cpu/classes/user:cpu-seconds"}, {Name: "/cpu/classes/gc/total:cpu-seconds"}}
	metrics.Read(s)
	total := 0.0
	for _, v := range s {
		if v.Value.Kind() == metrics.KindFloat64 {
			total += v.Value.Float64()
		}
	}
	return total
}

// BenchmarkCollectorPass measures what the collector spends to read, filter,
// redact, compress and write events to its spool: a pass over 20,000 events of
// four sources. It reports events per second, CPU seconds per thousand events
// (the Go runtime's own account, garbage collection included) and the heap
// the process held at the end, to be compared with the collector's limits: a
// fifth of one processor and 256 MiB.
//
//	go test -run '^$' -bench CollectorPass -benchmem ./agent/logcollect/
func BenchmarkCollectorPass(b *testing.B) {
	const perSource, sources = 5000, 4
	b.ReportAllocs()
	var peak uint64
	cpu0 := cpuSeconds()
	events := 0
	for b.Loop() {
		b.StopTimer()
		sp := &Spool{Dir: b.TempDir()}
		if err := sp.Open(); err != nil {
			b.Fatal(err)
		}
		var rs []Reader
		for i := range sources {
			rs = append(rs, &synth{name: "synth" + strconv.Itoa(i), source: "linux.app" + strconv.Itoa(i), total: perSource})
		}
		c := &Collector{Readers: rs, Spool: sp, BatchEvents: 5000}
		b.StartTimer()
		blocks := c.Pass(context.Background())
		b.StopTimer()
		if blocks == 0 {
			b.Fatal("no blocks written")
		}
		events += perSource * sources
		var m runtime.MemStats
		runtime.ReadMemStats(&m)
		peak = max(peak, m.HeapInuse)
		b.StartTimer()
	}
	el := b.Elapsed().Seconds()
	b.ReportMetric(float64(events)/el, "events/s")
	b.ReportMetric((cpuSeconds()-cpu0)*1e6/float64(max(events, 1)), "cpu-ms/1000-events")
	b.ReportMetric(float64(peak)/(1<<20), "heap-MiB")
}

// TestCollectorMemoryStaysUnderItsLimit pushes half a million events through
// the collector in passes and checks that the heap stays far below the 256 MiB
// the unit and the job object allow it (the runtime's own soft limit is 160).
func TestCollectorMemoryStaysUnderItsLimit(t *testing.T) {
	if testing.Short() {
		t.Skip("a long run")
	}
	sp := &Spool{Dir: t.TempDir()}
	if err := sp.Open(); err != nil {
		t.Fatal(err)
	}
	var rs []Reader
	for i := range 5 {
		rs = append(rs, &synth{name: "synth" + strconv.Itoa(i), source: "linux.app" + strconv.Itoa(i), total: 100_000})
	}
	c := &Collector{Readers: rs, Spool: sp}
	var peak uint64
	for range 30 {
		c.Pass(context.Background())
		var m runtime.MemStats
		runtime.ReadMemStats(&m)
		peak = max(peak, m.HeapInuse)
		// What the uploader would have taken.
		if blocks, err := sp.Pending(1 << 20); err == nil && len(blocks) > 0 {
			_ = sp.Ack(blocks[len(blocks)-1].Seq)
		}
	}
	t.Logf("peak heap %.1f MiB", float64(peak)/(1<<20))
	if peak > 96<<20 {
		t.Fatalf("the collector held %d MiB of heap", peak>>20)
	}
}

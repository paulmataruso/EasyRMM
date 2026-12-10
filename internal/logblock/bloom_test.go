package logblock

import (
	"fmt"
	"testing"
)

func TestBloomNoFalseNegatives(t *testing.T) {
	var evs []Event
	for i := range 400 {
		evs = append(evs, Event{Message: fmt.Sprintf("GET /index%d.html 200 client 10.0.%d.%d", i, i%250, i%7), ID: "http",
			Fields: map[string]string{"User": fmt.Sprintf("alice%d", i)}, Sensitive: map[string]string{"cmdline": "curl -s secret" + fmt.Sprint(i)}})
	}
	b := BuildBloom(evs)
	for _, n := range []string{"index17.html", "ALICE399", "10.0.3.", "curl -s secret5", "get /", "http"} {
		p, ok := NeedleProbe(n)
		if !ok || !p.MayContain(b) {
			t.Errorf("%q: the block holds it and the filter says it does not", n)
		}
	}
	if _, ok := NeedleProbe("ab"); ok {
		t.Error("a two-byte needle must skip nothing")
	}
}

func TestBloomSkipsAbsentNeedles(t *testing.T) {
	var evs []Event
	for i := range 400 {
		evs = append(evs, Event{Message: fmt.Sprintf("session opened for user%d by (uid=0)", i)})
	}
	b := BuildBloom(evs)
	if len(b) > bloomMax || len(b) < bloomMin {
		t.Fatalf("size %d", len(b))
	}
	fp := 0
	const trials = 2000
	for i := range trials {
		p, _ := NeedleProbe(fmt.Sprintf("zq%dxjv", i))
		if p.MayContain(b) {
			fp++
		}
	}
	if fp > trials/10 {
		t.Errorf("%d of %d absent needles were not skipped (filter %d bytes)", fp, trials, len(b))
	}
	if !(Probe{}).MayContain(nil) {
		t.Error("no filter may hold anything")
	}
}

func BenchmarkBuildBloom(b *testing.B) {
	var evs []Event
	for i := range 400 {
		evs = append(evs, Event{Message: fmt.Sprintf("Accepted publickey for user%d from 10.0.0.%d port 22 ssh2", i, i%250), Fields: map[string]string{"host": "web01"}})
	}
	b.ReportAllocs()
	for b.Loop() {
		BuildBloom(evs)
	}
}

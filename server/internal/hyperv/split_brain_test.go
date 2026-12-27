package hyperv

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

// The split-brain verdict (W3-7b): every row of the table, from the states the spike's S9 saw.
func TestJudgeSplit(t *testing.T) {
	created := time.Date(2026, 12, 27, 10, 0, 0, 0, time.UTC)
	now := created.Add(time.Hour)
	at := func(state string, ago time.Duration) inventorySight {
		return inventorySight{Fresh: true, Whole: true, Listed: state != "-", State: map[bool]string{true: "", false: state}[state == "-"], Taken: now.Add(-ago)}
	}
	before := inventorySight{Fresh: true, Whole: true, Listed: true, State: "running", Taken: created.Add(-time.Minute)}
	cases := map[string]struct {
		f    splitFacts
		want splitVerdict
	}{
		// A is still down: no read of it since the failover, and it does not answer.
		"A down": {splitFacts{A: before, B: at("running", time.Minute), BOnline: true}, splitVerdict{}},
		// A is back: read it first.
		"A back, not read since": {splitFacts{A: before, B: at("running", time.Minute), AOnline: true, BOnline: true}, splitVerdict{ReadA: true}},
		// S9: A came back with automatic start and runs its old copy while B runs the failed-over one.
		"both running": {splitFacts{A: at("running", time.Minute), B: at("running", time.Minute), AOnline: true, BOnline: true}, splitVerdict{Raise: true}},
		// S9: Hyper-V paused A's copy at its first replication cycle; it can still be resumed.
		"A paused critical": {splitFacts{A: at("paused_critical", time.Minute), B: at("running", time.Minute), AOnline: true, BOnline: true}, splitVerdict{Raise: true}},
		// B was failed over without starting the VM: one copy runs, no split brain.
		"B off":   {splitFacts{A: at("running", time.Minute), B: at("off", time.Minute), AOnline: true, BOnline: true}, splitVerdict{}},
		"A off":   {splitFacts{A: at("off", time.Minute), B: at("running", time.Minute), AOnline: true, BOnline: true}, splitVerdict{}},
		"A saved": {splitFacts{A: at("saved", time.Minute), B: at("running", time.Minute), AOnline: true, BOnline: true}, splitVerdict{}},
		// A's copy is live but B has not been read lately: ask B before raising.
		"B read too old": {splitFacts{A: at("running", time.Minute), B: at("running", 20*time.Minute), AOnline: true, BOnline: true}, splitVerdict{ReadB: true}},
		// Open: cleared by a read after it opened that shows either copy stopped.
		"open, A turned off": {splitFacts{A: at("off", time.Minute), B: at("running", time.Minute), Open: true, OpenedAt: now.Add(-5 * time.Minute), AOnline: true, BOnline: true},
			splitVerdict{Clear: true}},
		"open, B rolled back": {splitFacts{A: at("running", time.Minute), B: at("off", time.Minute), Open: true, OpenedAt: now.Add(-5 * time.Minute), AOnline: true, BOnline: true},
			splitVerdict{Clear: true}},
		"open, still both": {splitFacts{A: at("running", time.Minute), B: at("running", time.Minute), Open: true, OpenedAt: now.Add(-5 * time.Minute), AOnline: true, BOnline: true},
			splitVerdict{}},
		// A read from before the alert opened does not clear it.
		"open, the off read is older": {splitFacts{A: at("off", 10*time.Minute), B: at("running", time.Minute), Open: true, OpenedAt: now.Add(-5 * time.Minute), AOnline: true, BOnline: true},
			splitVerdict{ReadA: true}},
		// The old copy was removed: done, and an open alert closes.
		"A's copy removed": {splitFacts{A: at("-", time.Minute), B: at("running", time.Minute), Open: true, OpenedAt: now.Add(-5 * time.Minute), AOnline: true, BOnline: true},
			splitVerdict{Clear: true, Done: true}},
		"a cut list does not say it is gone": {splitFacts{A: inventorySight{Fresh: true, Taken: now.Add(-time.Minute)}, B: at("running", time.Minute), AOnline: true, BOnline: true},
			splitVerdict{}},
		"protected again":     {splitFacts{A: at("off", time.Minute), B: at("running", time.Minute), Protected: true}, splitVerdict{Done: true}},
		"a newer failover":    {splitFacts{A: before, B: at("running", time.Minute), Newer: true}, splitVerdict{Done: true}},
		"watched long enough": {splitFacts{A: before, B: at("running", time.Minute), Now: created.Add(splitBrainWatchFor + time.Hour)}, splitVerdict{Done: true}},
	}
	for name, c := range cases {
		c.f.Created = created
		if c.f.Now.IsZero() {
			c.f.Now = now
		}
		if got := judgeSplit(c.f); got != c.want {
			t.Errorf("%s: %+v, want %+v", name, got, c.want)
		}
	}
}

func TestLive(t *testing.T) {
	for state, want := range map[string]bool{"running": true, "paused": true, "paused_critical": true, "running_critical": true, "starting": true, "saving": true,
		"off": false, "saved": false, "off_critical": false, "saved_critical": false, "fast_saved": false, "hibernated": false, "": false} {
		if live(state) != want {
			t.Errorf("%q: live %v", state, !want)
		}
	}
}

// The real inventories of the lab proof (HV1 the old primary, HV2 the replica host, trimmed): after the unplanned failover HV1 came back and
// Hyper-V paused its copy while HV2's ran, so the alert is raised; HV1's copy turned off clears it; the copy removed ends the watch.
func TestJudgeSplitOnRealInventories(t *testing.T) {
	const vm = "CF9DE0B2-A43E-40C5-9DF5-848DD10FC96E"
	created := time.Date(2026, 12, 27, 1, 41, 0, 0, time.UTC)
	now := created.Add(10 * time.Minute)
	read := func(name string, ago time.Duration) inventorySight {
		data, err := os.ReadFile(filepath.Join("testdata", "split-brain", name+".json"))
		if err != nil {
			t.Fatal(err)
		}
		return parseInventory(data, now.Add(-ago), true).of("{" + vm + "}")
	}
	b := read("replica-host-both-live", time.Minute)
	cases := []struct {
		name string
		a    inventorySight
		open bool
		want splitVerdict
	}{
		{"the old copy paused, the replica running", read("old-primary-both-live", time.Minute), false, splitVerdict{Raise: true}},
		{"the old copy turned off", read("old-primary-a-off", time.Minute), true, splitVerdict{Clear: true}},
		{"the old copy removed", read("old-primary-a-gone", time.Minute), true, splitVerdict{Clear: true, Done: true}},
	}
	for _, c := range cases {
		f := splitFacts{A: c.a, B: b, Open: c.open, OpenedAt: created.Add(time.Minute), AOnline: true, BOnline: true, Created: created, Now: now}
		if got := judgeSplit(f); got != c.want {
			t.Errorf("%s: got %+v, want %+v", c.name, got, c.want)
		}
	}
	if got := parseInventory([]byte("not json"), now, true); got.Whole || got.of(vm).Listed {
		t.Errorf("a read that cannot be parsed must prove nothing, got %+v", got)
	}
}

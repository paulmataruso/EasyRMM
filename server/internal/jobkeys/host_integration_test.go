//go:build integration

package jobkeys

import (
	"context"
	"testing"

	"github.com/google/uuid"
)

// TestHostRingReadsWithoutOpeningASeed: the host's status command must work when the server cannot start, so its
// ring reads the table and opens no seed.
func TestHostRingReadsWithoutOpeningASeed(t *testing.T) {
	f := newFixture(t)
	f.exec(`UPDATE job_keys SET sealed_seed = 'not a sealed value' WHERE generation = 1`)

	for _, version := range []string{"", "1.2.3"} {
		host := NewHost(f.db, f.sealer, nil, quiet(), version, nil)
		if want := map[bool]string{true: "unknown", false: version}[version == ""]; host.version != want {
			t.Errorf("version %q is kept as %q, want %q", version, host.version, want)
		}
		keys, err := host.Snapshot(f.ctx)
		if err != nil || len(keys) != 1 || keys[0].Generation != 1 || keys[0].Held() {
			t.Fatalf("snapshot: %+v, %v", keys, err)
		}
	}
	// A read that cannot be made is an error, not an empty ring.
	ctx, cancel := context.WithCancel(f.ctx)
	cancel()
	if _, err := NewHost(f.db, f.sealer, nil, quiet(), "", nil).Snapshot(ctx); err == nil {
		t.Error("a ring that could not be read reads as empty")
	}
}

// TestNothingIsOfferedToADeviceThatCannotBeTold: what the heartbeat answer leaves out and why.
func TestNothingIsOfferedToADeviceThatCannotBeTold(t *testing.T) {
	f := newFixture(t)
	for name, dev := range map[string]func() uuid.UUID{
		"a device that is not there":                uuid.New,
		"a device that has never reported its keys": func() uuid.UUID { return f.device("silent") },
		"a device that is not enrolled": func() uuid.UUID {
			d := f.device("odd")
			f.exec(`UPDATE devices SET agent_public_key = NULL, enrolled_at = NULL WHERE id = $1`, d)
			f.report(d, f.ring.Newest())
			return d
		},
		"a device that knows every key": func() uuid.UUID {
			d := f.device("current")
			f.report(d, f.ring.Keys()...)
			return d
		},
	} {
		d := dev()
		if s := f.offer(d); s.Cutover != nil || s.Handover != nil {
			t.Errorf("%s was offered %+v", name, s)
		}
	}
}

// TestRunRemovesThisServersRowWhenItsContextEnds: a server that stops leaves no row behind, even though the context
// it was given has ended.
func TestRunRemovesThisServersRowWhenItsContextEnds(t *testing.T) {
	f := newFixture(t)
	if n := f.count(`SELECT count(*) FROM server_instances`); n != 1 {
		t.Fatalf("rows before: %d", n)
	}
	ctx, cancel := context.WithCancel(f.ctx)
	done := make(chan struct{})
	go func() { f.ring.Run(ctx); close(done) }()
	cancel()
	<-done
	if n := f.count(`SELECT count(*) FROM server_instances`); n != 0 {
		t.Errorf("rows after: %d", n)
	}
}

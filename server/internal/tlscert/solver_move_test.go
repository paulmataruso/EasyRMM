package tlscert

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/caddyserver/certmagic"
	"github.com/libdns/libdns"
	"github.com/mholt/acmez/v3/acme"
)

// txtHost is a DNS provider that keeps the TXT records it is asked to make.
type txtHost struct{ added, removed int }

func (h *txtHost) AppendRecords(_ context.Context, _ string, recs []libdns.Record) ([]libdns.Record, error) {
	h.added += len(recs)
	return recs, nil
}

func (h *txtHost) DeleteRecords(_ context.Context, _ string, recs []libdns.Record) ([]libdns.Record, error) {
	h.removed += len(recs)
	return recs, nil
}

func challengeFor(name string) acme.Challenge {
	return acme.Challenge{Type: acme.ChallengeTypeDNS01, Token: "tok", KeyAuthorization: "tok.thumb", Identifier: acme.Identifier{Type: "dns", Value: name}}
}

// TestDNSChallengesGoToTheSolverOfTheirZone: the solver is looked up when the challenge comes, kept for the
// challenge's three steps, and dropped when it is over; a name with no credentials fails the challenge.
func TestDNSChallengesGoToTheSolverOfTheirZone(t *testing.T) {
	host := &txtHost{}
	lookups := 0
	var fail error
	mux := newDNSSolverMux(func(_ context.Context, name string) (*certmagic.DNS01Solver, error) {
		lookups++
		switch {
		case fail != nil:
			return nil, fail
		case name == "nobody.example.com":
			return nil, nil
		}
		return &certmagic.DNS01Solver{DNSManager: certmagic.DNSManager{DNSProvider: struct {
			libdns.RecordAppender
			libdns.RecordDeleter
		}{host, host}, PropagationTimeout: -1}}, nil
	})
	ctx := context.Background()
	ch := challengeFor("rmm.example.com")

	if err := mux.Present(ctx, ch); err != nil || host.added != 1 {
		t.Fatalf("present: %v, %d records", err, host.added)
	}
	if err := mux.Wait(ctx, ch); err != nil {
		t.Fatalf("wait: %v", err)
	}
	if lookups != 1 {
		t.Errorf("the solver was looked up %d times for one challenge", lookups)
	}
	if err := mux.CleanUp(ctx, ch); err != nil || host.removed != 1 {
		t.Fatalf("clean up: %v, %d records removed", err, host.removed)
	}
	// A new challenge for the same name asks again.
	if err := mux.Present(ctx, ch); err != nil || lookups != 2 {
		t.Errorf("after clean up: %v, %d lookups", err, lookups)
	}

	// A name that has no credentials fails each step, and a failed lookup is said so.
	none := challengeFor("nobody.example.com")
	for step, f := range map[string]func(context.Context, acme.Challenge) error{"present": mux.Present, "wait": mux.Wait, "clean up": mux.CleanUp} {
		if err := f(ctx, none); err == nil || !strings.Contains(err.Error(), "no DNS-01 credentials") {
			t.Errorf("%s with no credentials: %v", step, err)
		}
	}
	fail = errors.New("database is down")
	other := challengeFor("other.example.com")
	for step, f := range map[string]func(context.Context, acme.Challenge) error{"present": mux.Present, "wait": mux.Wait, "clean up": mux.CleanUp} {
		if err := f(ctx, other); !errors.Is(err, fail) || !strings.Contains(err.Error(), "other.example.com") {
			t.Errorf("%s with a failed lookup: %v", step, err)
		}
	}
}

// TestAMovedCertificateWaitsForMeshCentralToReadTheOldOne: MeshCentral's name is swapped three minutes after its
// last read of the certificate's address; every other name is swapped at once.
func TestAMovedCertificateWaitsForMeshCentralToReadTheOldOne(t *testing.T) {
	now := time.Date(2026, 12, 3, 10, 0, 0, 0, time.UTC)
	slot := &MeshSlot{}
	if d := slot.Remaining(now); d != 0 {
		t.Errorf("never read: %s", d)
	}
	slot.lastRead = now.Add(-time.Minute)
	if d := slot.Remaining(now); d != 2*time.Minute {
		t.Errorf("read a minute ago: %s", d)
	}
	slot.lastRead = now.Add(-meshWait - time.Second)
	if d := slot.Remaining(now); d != 0 {
		t.Errorf("read long ago: %s", d)
	}

	slot.lastRead = now.Add(-time.Minute)
	s := &Service{set: Settings{MeshName: "Mesh.Example.com"}, slot: slot, deps: Deps{Now: func() time.Time { return now }}}
	if d := s.SwapDelay("mesh.example.com"); d != 2*time.Minute {
		t.Errorf("MeshCentral's name: %s", d)
	}
	if d := s.SwapDelay("rmm.example.com"); d != 0 {
		t.Errorf("another name: %s", d)
	}
	s.set.MeshName = ""
	if d := s.SwapDelay("mesh.example.com"); d != 0 {
		t.Errorf("no MeshCentral name: %s", d)
	}
}

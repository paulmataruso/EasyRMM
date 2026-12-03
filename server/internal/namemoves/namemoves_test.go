package namemoves

import (
	"errors"
	"testing"
	"time"
)

const (
	a = "https://old.example.net"
	b = "https://rmm.example.com"
	c = "https://rmm.example.org"
)

func at(sec int) time.Time { return time.Date(2026, 11, 28, 10, 0, sec, 0, time.UTC) }

// The updater's rollback takes this lock before it reads the move generation
// (ADR-0052); updater/internal/host repeats the number and tests it the same.
func TestMoveLockIsTheOneTheUpdaterTakes(t *testing.T) {
	if moveLock != 121364726246774 {
		t.Fatalf("the name move's advisory lock is %d; change updater/internal/host (moveLock) with it", moveLock)
	}
}

func TestPrimaryAndTarget(t *testing.T) {
	if _, ok := Primary(nil); ok {
		t.Fatal("a primary with no move")
	}
	if _, _, ok := Target(nil, a); ok {
		t.Fatal("a target with no move")
	}

	m1 := Move{Generation: 1, From: Pair{Console: a}, To: Pair{Console: b}, StartedAt: at(1)}
	moves := []Move{m1}
	if p, _ := Primary(moves); p.Console != b {
		t.Errorf("primary %v", p)
	}
	to, issued, ok := Target(moves, a)
	if !ok || to != b || !issued.Equal(at(1)) {
		t.Errorf("an agent on the old name: %v %v %v", to, issued, ok)
	}
	if _, _, ok := Target(moves, b); ok {
		t.Error("an agent already on the primary was offered a move")
	}
	if _, _, ok := Target(moves, "https://203.0.113.10"); ok {
		t.Error("an address that was never part of a move was offered one: IP access stays")
	}

	// Moved back: agents on the new name go to the old one, and the order
	// of instructions is the time of the move back.
	back := at(5)
	m1.MovedBack, m1.Generation = &back, 2
	moves = []Move{m1}
	if p, _ := Primary(moves); p.Console != a {
		t.Errorf("primary after moving back %v", p)
	}
	to, issued, ok = Target(moves, b)
	if !ok || to != a || !issued.Equal(back) {
		t.Errorf("after moving back: %v %v %v", to, issued, ok)
	}

	// A second move from the first: agents on either earlier name follow it.
	m2 := Move{Generation: 3, From: Pair{Console: b}, To: Pair{Console: c}, StartedAt: at(9)}
	m1.MovedBack = nil
	moves = []Move{m1, m2}
	for _, origin := range []string{a, b} {
		if to, _, ok := Target(moves, origin); !ok || to != c {
			t.Errorf("from %s: %v %v", origin, to, ok)
		}
	}
	if g := Generation(moves); g != 3 {
		t.Errorf("generation %d", g)
	}
}

func TestOriginAndGeneration(t *testing.T) {
	if o, err := Origin("HTTPS://Rmm.Example.com:443/"); err != nil || o != b {
		t.Errorf("%q %v", o, err)
	}
	for _, bad := range []string{"", "http://rmm.example.com", "rmm.example.com", "https://rmm.example.com/x", "https://u:p@rmm.example.com"} {
		if _, err := Origin(bad); !errors.Is(err, ErrInvalid) {
			t.Errorf("%q: %v", bad, err)
		}
	}
	now := time.UnixMilli(5000)
	if g := nextGeneration(10, now); g != 5000 {
		t.Errorf("time wins: %d", g)
	}
	// A clock behind a restored database never takes the number backwards.
	if g := nextGeneration(9000, now); g != 9001 {
		t.Errorf("last plus one: %d", g)
	}
}

func TestMeshActiveFollowsStepTwoOnly(t *testing.T) {
	env := Pair{Console: a, Mesh: "https://mesh.old.example.net"}
	remote := at(5)
	moves := []Move{{From: env, To: Pair{Console: b, Mesh: "https://mesh.rmm.example.com"}}}
	if got := MeshActive(moves, env); got != env.Mesh {
		t.Errorf("a move with no step 2: %q", got)
	}
	moves[0].RemoteAt = &remote
	if got := MeshActive(moves, env); got != "https://mesh.rmm.example.com" {
		t.Errorf("after step 2: %q", got)
	}
	back := at(9)
	moves[0].MovedBack = &back
	if got := MeshActive(moves, env); got != env.Mesh {
		t.Errorf("after moving back: %q", got)
	}
	// A later move without step 2 leaves MeshCentral where step 2 put it.
	moves[0].MovedBack = nil
	moves = append(moves, Move{From: moves[0].To, To: Pair{Console: c, Mesh: "https://mesh.rmm.example.org"}})
	if got := MeshActive(moves, env); got != "https://mesh.rmm.example.com" {
		t.Errorf("a later move without step 2: %q", got)
	}
	if got := MeshActive(nil, Pair{Console: a}); got != "" {
		t.Errorf("without remote access: %q", got)
	}
}

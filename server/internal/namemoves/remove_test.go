package namemoves

import "testing"

func TestOldNamesAreNeverIPAddresses(t *testing.T) {
	env := Pair{Console: "https://203.0.113.10", Mesh: "https://203.0.113.10:4443"}
	// An IP install moving to a name: nothing is retired, IP access stays.
	moves := []Move{{From: env, To: Pair{Console: b, Mesh: "https://mesh.rmm.example.com"}}}
	if c, m := OldNames(moves, env); len(c) != 0 || len(m) != 0 {
		t.Errorf("an IP address retired: %v %v", c, m)
	}
	// A name moving to a name retires the old pair, and not the new one.
	env = Pair{Console: a, Mesh: "https://mesh.old.example.net"}
	moves = []Move{{From: env, To: Pair{Console: b, Mesh: "https://mesh.rmm.example.com"}}}
	c, m := OldNames(moves, env)
	if len(c) != 1 || c[0] != a || len(m) != 0 {
		t.Errorf("old names before step 2, when MeshCentral is still on its old name: %v %v", c, m)
	}
	remote := at(2)
	moves[0].RemoteAt = &remote
	c, m = OldNames(moves, env)
	if len(c) != 1 || c[0] != a || len(m) != 1 || m[0] != "https://mesh.old.example.net" {
		t.Errorf("old names: %v %v", c, m)
	}
	// A move that was moved back retires nothing.
	back := at(5)
	moves[0].MovedBack = &back
	if c, m := OldNames(moves, env); len(c) != 0 || len(m) != 0 {
		t.Errorf("a move moved back retired %v %v", c, m)
	}
}

func TestRetiredNamesAnswerOnlyAfterStepFive(t *testing.T) {
	env := Pair{Console: a, Mesh: "https://mesh.old.example.net"}
	when := at(3)
	moves := []Move{{From: env, To: Pair{Console: b, Mesh: "https://mesh.rmm.example.com"}, RedirectAt: &when, RemoteAt: &when}}
	if _, gone := retiredFor(moves, env, "old.example.net"); gone {
		t.Error("retired before step 5")
	}
	moves[0].RemovedAt = &when
	for host, want := range map[string]bool{
		"old.example.net":      true,
		"OLD.example.net:443":  true,
		"mesh.old.example.net": true,
		"rmm.example.com":      false, // the primary
		"192.0.2.10":           false, // IP access
		"other.example.org":    false,
	} {
		primary, gone := retiredFor(moves, env, host)
		if gone != want || (gone && primary != b) {
			t.Errorf("%s: %q %v, want %v", host, primary, gone, want)
		}
	}
	// A move back (not allowed after step 5, but a later move may bring the
	// name back as its target) serves the name again.
	moves = append(moves, Move{From: Pair{Console: b}, To: Pair{Console: a}})
	if _, gone := retiredFor(moves, env, "old.example.net"); gone {
		t.Error("a name that is the primary again is retired")
	}
}

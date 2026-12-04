package namemoves

import (
	"testing"
	"time"
)

// Step 4: the old console name sends browsers to the new one, never an IP
// address, never once the move was moved back.
func TestRedirectTarget(t *testing.T) {
	when := at(3)
	moves := []Move{{From: Pair{Console: a}, To: Pair{Console: b}}}
	if _, ok := redirectTarget(moves, "old.example.net", "/devices"); ok {
		t.Error("redirected before step 4")
	}
	moves[0].RedirectAt = &when
	for _, c := range []struct {
		host, path, want string
		ok               bool
	}{
		{"old.example.net", "/devices?x=1", b + "/devices?x=1", true},
		{"OLD.example.net:443", "/", b + "/", true},
		{"old.example.net", "", b + "/", true},
		{"rmm.example.com", "/devices", "", false},       // the new name
		{"192.0.2.10", "/devices", "", false},            // IP access is never redirected
		{"[2001:db8::10]:8443", "/devices", "", false},   // nor is IPv6
		{"unrelated.example.org", "/devices", "", false}, // a name that was never part of the move
	} {
		got, ok := redirectTarget(moves, c.host, c.path)
		if ok != c.ok || got != c.want {
			t.Errorf("%s%s: %q %v, want %q %v", c.host, c.path, got, ok, c.want, c.ok)
		}
	}
	back := when.Add(time.Hour)
	moves[0].MovedBack = &back
	if _, ok := redirectTarget(moves, "old.example.net", "/devices"); ok {
		t.Error("still redirecting after the move was moved back")
	}
	// A second move: the first move's old name still redirects, to the latest.
	moves[0].MovedBack = nil
	moves = append(moves, Move{From: Pair{Console: b}, To: Pair{Console: c}, RedirectAt: &when})
	if got, ok := redirectTarget(moves, "old.example.net", "/x"); !ok || got != c+"/x" {
		t.Errorf("after a second move: %q %v", got, ok)
	}
	if got, ok := redirectTarget(moves, "rmm.example.com", "/x"); !ok || got != c+"/x" {
		t.Errorf("the second move's old name: %q %v", got, ok)
	}
}

func TestWellKnownPathsAreNotRedirected(t *testing.T) {
	s := New(Deps{})
	if _, ok := s.RedirectFor("old.example.net", "/.well-known/acme-challenge/x"); ok {
		t.Error("an ACME challenge was redirected")
	}
	if _, ok := s.RedirectFor("old.example.net", "/.well-known/webauthn"); ok {
		t.Error("the related origins document was redirected")
	}
}

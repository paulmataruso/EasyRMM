package namemoves

import (
	"testing"
	"time"
)

func TestPrimaryName(t *testing.T) {
	s := New(Deps{Env: Pair{Console: "https://env.example.test"}})
	// Seed the cache so no database is read.
	s.loaded = time.Now()
	if got := s.PrimaryName(); got != "https://env.example.test" {
		t.Fatalf("no move: %q", got)
	}
	s.rows = []Move{{From: Pair{Console: "https://env.example.test"}, To: Pair{Console: "https://new.example.test"}}}
	if got := s.PrimaryName(); got != "https://new.example.test" {
		t.Fatalf("after a move: %q", got)
	}
	back := time.Now()
	s.rows[0].MovedBack = &back
	if got := s.PrimaryName(); got != "https://env.example.test" {
		t.Fatalf("moved back: %q", got)
	}
}

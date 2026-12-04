package namemoves

import (
	"testing"
	"time"
)

func TestOpenFrom(t *testing.T) {
	now := time.Now()
	from, to := "https://old.example.com", "https://new.example.com"
	if got := OpenFrom(nil); got != "" {
		t.Fatalf("no moves: %q", got)
	}
	open := Move{From: Pair{Console: from}, To: Pair{Console: to}}
	if got := OpenFrom([]Move{open}); got != from {
		t.Fatalf("open move: %q", got)
	}
	back := open
	back.MovedBack = &now
	if got := OpenFrom([]Move{back}); got != "" {
		t.Fatalf("moved back: %q", got)
	}
	removed := open
	removed.RemovedAt = &now
	if got := OpenFrom([]Move{removed}); got != "" {
		t.Fatalf("removed: %q", got)
	}
	same := Move{From: Pair{Console: from}, To: Pair{Console: from}}
	if got := OpenFrom([]Move{same}); got != "" {
		t.Fatalf("same name: %q", got)
	}
}

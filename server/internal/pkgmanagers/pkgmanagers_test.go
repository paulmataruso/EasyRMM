package pkgmanagers

import (
	"testing"
	"time"
)

func TestDue(t *testing.T) {
	now := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)
	ago := func(d time.Duration) time.Time { return now.Add(-d) }
	for _, c := range []struct {
		name string
		st   State
		want bool
	}{
		{"never asked", State{Reported: true}, true},
		{"never asked, not reported", State{}, true},
		{"both work, checked a day ago", State{Reported: true, AllOK: true, Attempted: ago(24 * time.Hour)}, false},
		{"both work, checked 8 days ago", State{Reported: true, AllOK: true, Attempted: ago(8 * 24 * time.Hour)}, true},
		{"an old agent that does not report, asked a day ago", State{Attempted: ago(24 * time.Hour)}, false},
		{"an old agent that does not report, asked 8 days ago", State{Attempted: ago(8 * 24 * time.Hour)}, true},
		{"one fails, first try 5 hours ago", State{Reported: true, Attempted: ago(5 * time.Hour), Attempts: 1}, false},
		{"one fails, first try 7 hours ago", State{Reported: true, Attempted: ago(7 * time.Hour), Attempts: 1}, true},
		{"one fails, second try 7 hours ago: waits 12", State{Reported: true, Attempted: ago(7 * time.Hour), Attempts: 2}, false},
		{"one fails, second try 13 hours ago", State{Reported: true, Attempted: ago(13 * time.Hour), Attempts: 2}, true},
		{"one fails, many tries: never more than 72 hours", State{Reported: true, Attempted: ago(73 * time.Hour), Attempts: 40}, true},
		{"one fails, many tries, 60 hours ago", State{Reported: true, Attempted: ago(60 * time.Hour), Attempts: 40}, false},
	} {
		if got := Due(c.st, now); got != c.want {
			t.Errorf("%s: Due = %v, want %v", c.name, got, c.want)
		}
	}
}

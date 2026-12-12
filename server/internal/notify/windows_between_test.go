package notify

import (
	"testing"
	"time"
)

func TestWindowBetweenListsEachOccurrenceInTheRange(t *testing.T) {
	ny, err := time.LoadLocation("America/New_York")
	if err != nil {
		t.Skip("no zone data")
	}
	weekly := &Window{Kind: "weekly", Days: []int{2, 4}, Start: "23:00", LengthMinutes: 180, Enabled: true}
	from := time.Date(2026, 1, 5, 0, 0, 0, 0, time.UTC) // Monday
	got := weekly.between(ny, from, from.AddDate(0, 0, 7))
	if len(got) != 2 {
		t.Fatalf("%d occurrences: %+v", len(got), got)
	}
	// Tuesday 23:00 in New York is Wednesday 04:00 UTC, three hours long, across midnight.
	if want := time.Date(2026, 1, 7, 4, 0, 0, 0, time.UTC); !got[0].start.Equal(want) || got[0].end.Sub(got[0].start) != 3*time.Hour {
		t.Fatalf("first: %+v", got[0])
	}
	// One that began before the range and is still open at its start counts.
	late := weekly.between(ny, time.Date(2026, 1, 7, 5, 0, 0, 0, time.UTC), time.Date(2026, 1, 7, 6, 0, 0, 0, time.UTC))
	if len(late) != 1 {
		t.Fatalf("an open occurrence at the start: %+v", late)
	}
	if none := weekly.between(ny, time.Date(2026, 1, 7, 8, 0, 0, 0, time.UTC), time.Date(2026, 1, 7, 12, 0, 0, 0, time.UTC)); len(none) != 0 {
		t.Fatalf("a quiet range: %+v", none)
	}

	once := &Window{Kind: "once", StartsAt: "2026-01-10T01:00", LengthMinutes: 60, Enabled: true}
	if got := once.between(ny, from, from.AddDate(0, 0, 3)); len(got) != 0 {
		t.Fatalf("a once window after the range: %+v", got)
	}
	if got := once.between(ny, from, from.AddDate(0, 0, 14)); len(got) != 1 || !got[0].start.Equal(time.Date(2026, 1, 10, 6, 0, 0, 0, time.UTC)) {
		t.Fatalf("a once window in the range: %+v", got)
	}
	if got := (&Window{Kind: "weekly", Start: "bad"}).between(ny, from, from.AddDate(0, 0, 7)); got != nil {
		t.Fatalf("a bad start: %+v", got)
	}
}

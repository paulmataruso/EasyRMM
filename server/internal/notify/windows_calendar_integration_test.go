//go:build integration

package notify

import (
	"testing"
	"time"
)

// The calendar of scheduled tasks lists the occurrences of the windows that allow tasks, and only those the caller may see.
func TestWindowCalendarListsOnlyTaskWindowsTheCallerSees(t *testing.T) {
	f := newFx(t)
	site := f.site(f.orgA, "Main", "UTC")
	admin := f.orgAdmin(f.orgA)
	for name, purpose := range map[string]string{"alerts only": PurposeNotifications, "tasks": PurposeTasks, "both": PurposeBoth} {
		w, err := f.svc.CreateWindow(f.ctx, admin, site, Window{Name: name, Kind: "weekly", Days: []int{0, 1, 2, 3, 4, 5, 6}, Start: "01:00", LengthMinutes: 60, Enabled: true, Purpose: purpose})
		if err != nil {
			t.Fatal(err)
		}
		if w.Purpose != purpose {
			t.Fatalf("%s: purpose %q", name, w.Purpose)
		}
	}
	from := f.now().Truncate(24 * time.Hour)
	got, err := f.svc.WindowCalendar(f.ctx, admin, nil, nil, from, from.AddDate(0, 0, 3))
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 6 || got[0].SiteName != "Main" || got[0].End.Sub(got[0].Start) != time.Hour {
		t.Fatalf("%d occurrences: %+v", len(got), got)
	}
	for _, w := range got {
		if w.Name == "alerts only" {
			t.Fatalf("a window that holds notifications only is on the task calendar: %+v", w)
		}
	}
	if one, _ := f.svc.WindowCalendar(f.ctx, admin, &f.orgA, &site, from, from.AddDate(0, 0, 1)); len(one) != 2 {
		t.Fatalf("one day: %+v", one)
	}
	if other, _ := f.svc.WindowCalendar(f.ctx, f.orgAdmin(f.orgB), nil, nil, from, from.AddDate(0, 0, 3)); len(other) != 0 {
		t.Fatalf("another organization sees %d occurrences", len(other))
	}
}

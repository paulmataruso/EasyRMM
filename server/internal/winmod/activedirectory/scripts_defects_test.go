package activedirectory

import (
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
)

func scriptOf(t *testing.T, action string) string {
	t.Helper()
	a, ok := catalog(t).Lookup("active_directory." + action)
	if !ok {
		t.Fatalf("no action %s", action)
	}
	return a.Script
}

// Get-ADReplicationFailure keeps a record for a link after it heals, with FailureCount back at 0. Only a record whose
// count is above 0 is a failure, or replication stays critical for hours after the links recover.
func TestHealthReadCountsOnlyLiveReplicationFailures(t *testing.T) {
	s := scriptOf(t, "health_read")
	i := strings.Index(s, "$failures = @(")
	j := strings.Index(s, "$failureCount = $failures.Count")
	if i < 0 || j < i {
		t.Fatal("health_read does not build a failure list and count it")
	}
	if !strings.Contains(s[i:j], `[int](Get-Prop $_ 'FailureCount') -gt 0`) {
		t.Error("health_read counts records whose FailureCount is 0")
	}
}

// user_list reads a page, not the whole container: a sorted virtual list view starting at the cursor, not a
// Get-ADUser over every account for each page.
func TestUserListPagesByCursor(t *testing.T) {
	s := scriptOf(t, "user_list")
	for _, want := range []string{"DirectoryVirtualListView", "SortOption", "ApproximateTotal", "'too_many'", "20000"} {
		if !strings.Contains(s, want) {
			t.Errorf("user_list lacks %s", want)
		}
	}
	for _, bad := range []string{"Get-ADUser -SearchBase", "ResultSetSize", "Sort-Object"} {
		if strings.Contains(s, bad) {
			t.Errorf("user_list still uses %s, which reads the whole container for every page", bad)
		}
	}
}

// A record of a controller that is gone stays in the list, marked stale, and is never chosen, even when it is pinned
// or says it holds the PDC emulator role.
func TestStaleControllerRecords(t *testing.T) {
	now := time.Date(2026, 12, 5, 12, 0, 0, 0, time.UTC)
	seen := func(ago time.Duration) *time.Time { v := now.Add(-ago); return &v }
	live := Candidate{DeviceID: uuid.UUID{15: 1}, Controller: "EASYRMM-DC.test.lab", Online: true, Health: HealthHealthy, LastSeen: seen(time.Minute)}
	old := Candidate{DeviceID: uuid.UUID{15: 2}, Controller: "EASYRMM-DC.test.lab", PDC: true, Health: HealthHealthy, LastSeen: seen(30 * time.Hour)}
	gone := Candidate{DeviceID: uuid.UUID{15: 3}, Controller: "OTHER.test.lab", Health: HealthHealthy, LastSeen: seen(StaleAfter + time.Hour)}
	napping := Candidate{DeviceID: uuid.UUID{15: 4}, Controller: "NAP.test.lab", Health: HealthHealthy, LastSeen: seen(2 * time.Hour)}
	never := Candidate{DeviceID: uuid.UUID{15: 5}, Controller: "NEVER.test.lab", Health: HealthHealthy}
	cands := []Candidate{live, old, gone, napping, never}
	markStale(cands, now)
	for i, want := range []bool{false, true, true, false, true} {
		if cands[i].Stale != want {
			t.Errorf("controller %d: stale = %v, want %v", i+1, cands[i].Stale, want)
		}
	}
	if got, why := Select(cands, old.DeviceID); got == nil || got.DeviceID != live.DeviceID || why != "heartbeat" {
		t.Errorf("a stale pin and a stale PDC: got %v %q", got, why)
	}
	if (Candidate{Online: true, Stale: true}).qualifies() {
		t.Error("a stale controller qualifies")
	}
}

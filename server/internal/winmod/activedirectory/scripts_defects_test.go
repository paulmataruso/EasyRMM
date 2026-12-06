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

// user_list reads a page, not the container, and keeps nothing between pages: one search sorted by account name, started at the
// cursor by a range on the indexed account name and stopped after a batch. The earlier ways each cost a whole container per page at
// 20,000 accounts (14 to 44 seconds): the virtual list view fails past MaxTempTableSize, and the fallback read and sorted every account
// on every call.
func TestUserListReadsOnlyFromTheCursor(t *testing.T) {
	s := scriptOf(t, "user_list")
	for _, want := range []string{"'(sAMAccountName>=' + (ConvertTo-LdapPrefix $afterSam)", ".SizeLimit = $batch", "SortOption]::new('sAMAccountName'", "Get-UserFilter $match $state $cursor"} {
		if !strings.Contains(s, want) {
			t.Errorf("user_list lacks %s", want)
		}
	}
	for _, bad := range []string{"VirtualListView", "[System.Array]::Sort", ".PageSize", "Sort-Object", "'too_many'", "critical extension", "Set-Content", "Out-File", "WriteAllText"} {
		if strings.Contains(s, bad) {
			t.Errorf("user_list still uses %s: a page must cost about the page, with nothing kept on the computer", bad)
		}
	}
	// The cursor row is the last row of the page before and is not shown again.
	if !strings.Contains(s, "$sam.Equals($cursor, 'OrdinalIgnoreCase')) { continue }") {
		t.Error("user_list shows the cursor row twice")
	}
}

// The states the directory can filter are filtered there; lockout, expiry and staleness are checked on the rows.
func TestUserListStateFilters(t *testing.T) {
	s := scriptOf(t, "user_list")
	for _, want := range []string{"(userAccountControl:1.2.840.113556.1.4.803:=2)", "(!(lastLogonTimestamp=*))", "(lockoutTime>=1)"} {
		if !strings.Contains(s, want) {
			t.Errorf("user_list lacks %s", want)
		}
	}
	for _, bad := range []string{"$state -eq 'disabled' -and $enabled", "$state -eq 'never_logged_on' -and $hasLast"} {
		if strings.Contains(s, bad) {
			t.Errorf("user_list still drops rows client-side: %s", bad)
		}
	}
}

// An idle, healthy replication pair is quiet for up to an hour inside a site (the directory replicates on change, and once an hour
// when nothing changes) and for the site link's interval between sites. The check must not warn before twice that.
func TestHealthReadReplicationLagFollowsTheLinkSchedule(t *testing.T) {
	s := scriptOf(t, "health_read")
	if strings.Contains(s, "AddMinutes(-15)") {
		t.Error("health_read still warns after 15 minutes, which is a healthy idle pair")
	}
	for _, want := range []string{"$every = 60", "Get-ADReplicationSiteLink", "ReplicationFrequencyInMinutes", "AddMinutes(-(2 * $every))", "CN=Servers,CN=([^,]+),CN=Sites"} {
		if !strings.Contains(s, want) {
			t.Errorf("health_read lacks %s", want)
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

// A typed match is an ambiguous name resolution (the directory's indexed name attributes: account name, name, display name, first and last
// name) plus a sign-in name prefix, built in a function from a value whose every character but a letter or digit is hex-escaped. A last
// name found nothing when the match covered only the account name, name and sign-in name.
func TestUserListMatchCoversNamesAsAnEscapedDirectoryFilter(t *testing.T) {
	s := scriptOf(t, "user_list")
	for _, want := range []string{"function Get-UserFilter", "function ConvertTo-LdapPrefix", "'(|(anr=' + $prefixText + ')(userPrincipalName=' + $prefixText + '*))'", "ToString('x2')"} {
		if !strings.Contains(s, want) {
			t.Errorf("user_list lacks %s", want)
		}
	}
	if strings.Contains(s, "(sAMAccountName=' + $prefixText") || strings.Contains(s, "$sam.StartsWith($match") {
		t.Error("user_list matches only on the account name, or client-side after reading every row")
	}
	if !strings.Contains(s, "[System.DirectoryServices.DirectorySearcher]::new($root, (Get-UserFilter") {
		t.Error("the searcher does not use the built filter")
	}
	// Only the escaped text and constants go into the filter: the match and the cursor both pass through ConvertTo-LdapPrefix.
	if !strings.Contains(s, "ConvertTo-LdapPrefix $typedText") || !strings.Contains(s, "(ConvertTo-LdapPrefix $afterSam)") {
		t.Error("a value reaches the filter without the escape")
	}
}

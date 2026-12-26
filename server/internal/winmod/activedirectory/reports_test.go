package activedirectory

import (
	"encoding/json"
	"strings"
	"testing"
)

// Every report the server accepts has a filter in the script, and the options
// are bounded.
func TestReportNamesAndOptions(t *testing.T) {
	s := scriptOf(t, "account_report")
	for _, name := range reportNames {
		if !strings.Contains(s, "\n        '"+name+"' { ") {
			t.Errorf("account_report has no filter for %s", name)
		}
	}
	a, _ := catalog(t).Lookup("active_directory.account_report")
	for _, bad := range []string{`{}`, `{"report":"everything"}`, `{"report":"disabled","days":0}`, `{"report":"disabled","days":3651}`, `{"report":"disabled","pageSize":201}`} {
		if _, err := a.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("%s was accepted", bad)
		}
	}
	l, _ := catalog(t).Lookup("active_directory.lockout_events")
	if _, err := l.Validate(json.RawMessage(`{"days":91}`)); err == nil {
		t.Error("lockout_events accepted 91 days")
	}
}

// A report reads a page from the cursor, never the whole domain.
func TestReportReadsOnlyFromTheCursor(t *testing.T) {
	s := scriptOf(t, "account_report")
	for _, want := range []string{"'(sAMAccountName>=' + (ConvertTo-LdapPrefix $startAt)", "(Get-PageFilter $parts $cursor)", ".SizeLimit = $batch", "SortOption]::new('sAMAccountName'"} {
		if !strings.Contains(s, want) {
			t.Errorf("account_report lacks %s", want)
		}
	}
}

package devices

import (
	"testing"
	"time"
)

// The Defender and Backup columns read a module snapshot as the cards do
// (ADR-0074, ADR-0077), and the filters take each state and "attention".
func TestSecurityColumnStates(t *testing.T) {
	for in, want := range map[string]string{
		`not json`: "",
		`{"runningMode":"Passive Mode","realTimeProtectionEnabled":true}`:                                       DefenderPassive,
		`{"realTimeProtectionEnabled":false}`:                                                                   DefenderOff,
		`{"realTimeProtectionEnabled":true,"tamperProtected":false}`:                                            DefenderTamperOff,
		`{"realTimeProtectionEnabled":true,"tamperProtected":true,"signatureAgeDays":7}`:                        DefenderOld,
		`{"tamperProtected":true}`:                                                                              "",
		`{"realTimeProtectionEnabled":true,"tamperProtected":true,"signatureAgeDays":1,"runningMode":"Normal"}`: DefenderProtected,
	} {
		if got := defenderState([]byte(in)); got != want {
			t.Errorf("defender %s: %q, want %q", in, got, want)
		}
	}

	at := time.Date(2026, 12, 4, 12, 0, 0, 0, time.UTC)
	for name, tc := range map[string]struct {
		role, data, want string
	}{
		"nothing stored":   {"", ``, ""},
		"not installed":    {"not_installed", `{"installed":true}`, ""},
		"not configured":   {"", `{"installed":true}`, BackupNotConfigured},
		"failed":           {"", `{"installed":true,"configured":true,"lastSuccess":"2026-12-03T00:00:00Z","lastFailure":"2026-12-04T00:00:00Z"}`, BackupFailed},
		"never succeeded":  {"", `{"installed":true,"configured":true}`, BackupOverdue},
		"two days ago":     {"", `{"installed":true,"configured":true,"lastSuccess":"2026-12-02T11:00:00Z"}`, BackupOverdue},
		"yesterday":        {"", `{"installed":true,"configured":true,"lastSuccess":"2026-12-03T11:00:00Z"}`, BackupStale},
		"this morning":     {"", `{"installed":true,"configured":true,"lastSuccess":"2026-12-04T06:00:00Z"}`, BackupOK},
		"failed then fine": {"", `{"installed":true,"configured":true,"lastSuccess":"2026-12-04T06:00:00Z","lastFailure":"2026-12-03T06:00:00Z"}`, BackupOK},
	} {
		if got := backupState(tc.role, []byte(tc.data), at); got != tc.want {
			t.Errorf("backup, %s: %q, want %q", name, got, tc.want)
		}
	}

	if err := checkSecurityFilters(Query{Defender: "attention", Backup: "attention"}); err != nil {
		t.Errorf("attention filters: %v", err)
	}
	if checkSecurityFilters(Query{Defender: "green"}) == nil || checkSecurityFilters(Query{Backup: "green"}) == nil {
		t.Error("an unknown filter was taken")
	}
	for _, tc := range []struct {
		state, filter string
		want          bool
	}{
		{DefenderOff, "", true}, {DefenderOff, DefenderAttention, true}, {DefenderProtected, DefenderAttention, false},
		{DefenderPassive, DefenderPassive, true}, {DefenderOld, DefenderPassive, false},
	} {
		if got := matchesDefender(tc.state, tc.filter); got != tc.want {
			t.Errorf("defender %q under %q: %v", tc.state, tc.filter, got)
		}
	}
	for _, tc := range []struct {
		state, filter string
		want          bool
	}{
		{BackupOK, "", true}, {BackupOverdue, BackupAttention, true}, {BackupStale, BackupAttention, false},
		{BackupStale, BackupStale, true}, {BackupOK, BackupStale, false},
	} {
		if got := matchesBackup(tc.state, tc.filter); got != tc.want {
			t.Errorf("backup %q under %q: %v", tc.state, tc.filter, got)
		}
	}
}

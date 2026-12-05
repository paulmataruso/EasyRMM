package logcollect

import (
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/logblock"
)

func ev(source, id, level string, f map[string]string) logblock.Event {
	return logblock.Event{Source: source, ID: id, Level: level, Fields: f}
}

func TestDefaultFilters(t *testing.T) {
	cases := []struct {
		name string
		e    logblock.Event
		keep bool
	}{
		{"log cleared", ev("windows.security", "1102", "info", nil), true},
		{"a sign-in", ev("windows.security", "4624", "info", map[string]string{"TargetUserName": "alice", "LogonType": "2"}), true},
		{"a system account's sign-in", ev("windows.security", "4624", "info", map[string]string{"TargetUserName": "SYSTEM"}), false},
		{"a service sign-in", ev("windows.security", "4624", "info", map[string]string{"TargetUserName": "svc", "LogonType": "5"}), false},
		{"a computer account on the network", ev("windows.security", "4624", "info", map[string]string{"TargetUserName": "PC1$", "LogonType": "3"}), false},
		{"special logon of SYSTEM", ev("windows.security", "4672", "info", map[string]string{"SubjectUserName": "SYSTEM"}), false},
		{"special logon of an admin", ev("windows.security", "4672", "info", map[string]string{"SubjectUserName": "bob"}), true},
		{"NTLM success", ev("windows.security", "4776", "info", nil), false},
		{"NTLM failure", ev("windows.security", "4776", "warn", nil), true},
		{"every sign-out", ev("windows.security", "4634", "info", nil), false},
		{"a group's members listed", ev("windows.security", "4799", "info", nil), false},
		{"system error", ev("windows.system", "9999", "error", nil), true},
		{"system info", ev("windows.system", "9999", "info", nil), false},
		{"service installed", ev("windows.system", "7045", "info", nil), true},
		{"Defender detection", ev("windows.defender", "1116", "warn", nil), true},
		{"Defender scan started", ev("windows.defender", "1000", "info", nil), false},
		{"script block", ev("windows.powershell", "4104", "info", nil), true},
		{"module logging", ev("windows.powershell", "4103", "info", nil), false},
		{"Sysmon process", ev("windows.sysmon", "1", "info", nil), true},
		{"Sysmon network", ev("windows.sysmon", "3", "info", nil), false},
		{"RDP", ev("windows.rdp", "1149", "info", nil), true},
		{"Hyper-V error", ev("windows.hyperv", "18590", "error", nil), true},
		{"Hyper-V info", ev("windows.hyperv", "18500", "info", nil), false},
		{"WMI subscription", ev("windows.wmi", "5861", "info", nil), true},
		{"auditd keyed", ev("linux.audit", "SYSCALL", "info", map[string]string{"key": "easyrmm-logs-identity"}), true},
		{"auditd hardening key", ev("linux.audit", "SYSCALL", "info", map[string]string{"key": "easyrmm-hardening-x"}), true},
		{"auditd other syscall", ev("linux.audit", "SYSCALL", "info", map[string]string{"key": "mine"}), false},
		{"auditd sign-in", ev("linux.audit", "USER_LOGIN", "info", nil), true},
		{"auditd anomaly", ev("linux.audit", "ANOM_PROMISCUOUS", "warn", nil), true},
		{"journal error", ev("linux.system", "", "error", nil), true},
		{"journal info", ev("linux.system", "", "info", nil), false},
		{"auth anything", ev("linux.auth", "sshd", "info", nil), true},
		{"antivirus anything", ev("linux.av", "clamd", "debug", nil), true},
		{"a custom source", ev("custom.x", "1", "debug", nil), true},
	}
	for _, c := range cases {
		if got := KeepEvent(c.e); got != c.keep {
			t.Errorf("%s: kept %v, want %v", c.name, got, c.keep)
		}
	}
}

func TestEverySourceHasAFilterAndAClass(t *testing.T) {
	for _, c := range DefaultChannels {
		if _, ok := DefaultFilters[c.Source]; !ok {
			t.Errorf("%s has no filter", c.Source)
		}
	}
	for _, s := range []string{SourceAuth, SourceAudit, SourceAV, SourceSystem} {
		if _, ok := DefaultFilters[s]; !ok {
			t.Errorf("%s has no filter", s)
		}
	}
}

func TestCollectorDropsWhatTheFilterDrops(t *testing.T) {
	sp := newSpool(t)
	evs := append(events(3, SourceSystem), events(2, SourceAuth)...) // events carry level "" and id 7
	c := &Collector{Readers: []Reader{&fakeReader{name: "j", events: evs}}, Spool: sp}
	if n := c.Pass(t.Context()); n != 1 {
		t.Fatalf("wrote %d blocks, want only the auth one", n)
	}
	blocks, _ := sp.Pending(5)
	if len(blocks) != 1 || blocks[0].Source != SourceAuth {
		t.Errorf("%+v", blocks)
	}
}

func TestOptionalChannelIsLookedForAgain(t *testing.T) {
	now := time.Date(2026, 12, 3, 9, 0, 0, 0, time.UTC)
	there := false
	inner := &fakeReader{name: "x", events: events(1, "windows.sysmon")}
	o := &Optional{Reader: inner, Exists: func() bool { return there }, Now: func() time.Time { return now }}
	if evs, _, err := o.Read(t.Context(), "", now, 10); err != nil || len(evs) != 0 {
		t.Fatalf("absent channel read: %v %v", evs, err)
	}
	there = true
	now = now.Add(time.Minute)
	if evs, _, _ := o.Read(t.Context(), "", now, 10); len(evs) != 0 {
		t.Error("looked again too soon")
	}
	now = now.Add(11 * time.Minute)
	if evs, _, _ := o.Read(t.Context(), "", now, 10); len(evs) != 1 {
		t.Error("a channel that appeared was not read")
	}
	if _, ok := ReaderFor(Channel{"Security", "windows.security"}).(*WindowsChannel); !ok {
		t.Error("a required channel is wrapped")
	}
	if _, ok := ReaderFor(Channel{"Microsoft-Windows-Sysmon/Operational", "windows.sysmon"}).(*Optional); !ok {
		t.Error("Sysmon is not optional")
	}
}

func TestJournalClassifiesAntivirusUnits(t *testing.T) {
	line := `{"__CURSOR":"c1","__REALTIME_TIMESTAMP":"1700000000000000","MESSAGE":"found","_SYSTEMD_UNIT":"clamav-daemon.service","SYSLOG_IDENTIFIER":"clamd","PRIORITY":"6"}`
	e, _, ok := ParseJournal([]byte(line))
	if !ok || e.Source != SourceAV {
		t.Errorf("%+v", e)
	}
	if !avUnit("clamd@scan.service") || avUnit("nginx.service") || !avUnit("mdatp.service") {
		t.Error("avUnit")
	}
}

func TestHyperVChannelsAreOptional(t *testing.T) {
	n := 0
	for _, c := range DefaultChannels {
		if c.Source != "windows.hyperv" {
			continue
		}
		n++
		if _, ok := ReaderFor(c).(*Optional); !ok {
			t.Errorf("%s is read where it is absent", c.Name)
		}
	}
	if n != 2 {
		t.Errorf("%d Hyper-V channels, want 2", n)
	}
}

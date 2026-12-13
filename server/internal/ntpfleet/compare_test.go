package ntpfleet

import (
	"reflect"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/ntp"
)

func TestServers(t *testing.T) {
	got, ok := Servers("Time.Example.com  b.example,A.example\n10.0.0.1 b.example")
	if !ok || !reflect.DeepEqual(got, []string{"time.example.com", "b.example", "a.example", "10.0.0.1"}) {
		t.Fatalf("%v %v", got, ok)
	}
	for _, bad := range []string{"a;b", "-x", "a/b", "$(x)", "a b c d e f g h i"} {
		if _, ok := Servers(bad); ok {
			t.Errorf("%q accepted", bad)
		}
	}
	if list, ok := Servers(""); !ok || len(list) != 0 {
		t.Errorf("empty: %v %v", list, ok)
	}
	if WindowsSource([]string{"a.example", "b.example"}) != "a.example,0x9 b.example,0x9" {
		t.Error("windows source")
	}
	if !ValidLinuxZone("America/New_York") || ValidLinuxZone("../etc") || ValidLinuxZone("a b") || ValidLinuxZone("") {
		t.Error("linux zone")
	}
	if !ValidWindowsZone("Eastern Standard Time") || ValidWindowsZone("A;B") || ValidWindowsZone("") {
		t.Error("windows zone")
	}
}

func win(zone, servers string, domain ntp.Domain) Have {
	var st ntp.Status
	st.Timezone.ID = zone
	st.Config.NTPServer = servers
	st.Domain = domain
	return WindowsHave(st)
}

func TestCompare(t *testing.T) {
	want := &Want{Servers: []string{"a.example", "b.example"}, Timezone: "Eastern Standard Time"}
	for _, c := range []struct {
		name     string
		w        *Want
		h        Have
		attempts int
		status   string
		zone     bool
		servers  bool
		skip     string
	}{
		{"no policy", nil, win("UTC", "x", ntp.Domain{}), 0, StatusNone, false, false, ""},
		{"unknown", want, Have{Platform: "windows"}, 0, StatusUnknown, false, false, ""},
		{"in step, flags ignored", want, win("Eastern Standard Time", "B.example,0x8 a.example,0x9", ntp.Domain{}), 0, StatusOK, false, false, ""},
		{"zone", want, win("UTC", "a.example,0x9 b.example,0x9", ntp.Domain{}), 0, StatusDrift, true, false, ""},
		{"servers", want, win("Eastern Standard Time", "a.example,0x9", ntp.Domain{}), 0, StatusDrift, false, true, ""},
		{"nothing set", want, win("Eastern Standard Time", "", ntp.Domain{}), 0, StatusDrift, false, true, ""},
		{"failing", want, win("UTC", "a.example", ntp.Domain{}), MaxAttempts, StatusFailing, true, true, ""},
		{"domain member keeps its source", want, win("Eastern Standard Time", "time.windows.com", ntp.Domain{Joined: true, Role: 3}), 0, StatusBlocked, false, false, SkipDomain},
		{"domain member, zone still set", want, win("UTC", "time.windows.com", ntp.Domain{Joined: true, Role: 3}), 0, StatusDrift, true, false, SkipDomain},
		{"PDC emulator takes it", want, win("Eastern Standard Time", "time.windows.com", ntp.Domain{Joined: true, Role: 5, IsPDC: true}), 0, StatusDrift, false, true, ""},
		{"domain confirmed", &Want{Servers: []string{"a.example"}, AllowDom: true}, win("UTC", "time.windows.com", ntp.Domain{Joined: true, Role: 3}), 0, StatusDrift, false, true, ""},
		{"zone only policy ignores sources", &Want{Timezone: "UTC"}, win("UTC", "anything", ntp.Domain{Joined: true, Role: 3}), 0, StatusOK, false, false, ""},
		{"linux in step", &Want{Servers: []string{"a.example"}, Timezone: "Europe/Berlin"},
			LinuxHave(LinuxStatus{Daemon: "chrony", Timezone: "Europe/Berlin", Managed: []string{"a.example"}}), 0, StatusOK, false, false, ""},
		{"linux servers", &Want{Servers: []string{"a.example"}},
			LinuxHave(LinuxStatus{Daemon: "timesyncd", Timezone: "UTC"}), 0, StatusDrift, false, true, ""},
		{"linux with no time service", &Want{Servers: []string{"a.example"}},
			LinuxHave(LinuxStatus{Daemon: "none", Timezone: "UTC"}), 0, StatusBlocked, false, false, SkipUnsupported},
		{"linux with ntpd, zone", &Want{Servers: []string{"a.example"}, Timezone: "Europe/Berlin"},
			LinuxHave(LinuxStatus{Daemon: "ntpd", Timezone: "UTC"}), 0, StatusDrift, true, false, SkipUnsupported},
	} {
		v := Compare(c.w, c.h, c.attempts)
		if v.Status != c.status || v.NeedZone != c.zone || v.NeedServers != c.servers || v.Skip != c.skip {
			t.Errorf("%s: %+v", c.name, v)
		}
	}
}

func TestParseResult(t *testing.T) {
	out := "some output\n" + ResultPrefix + `{"ok":true,"action":"status","daemon":"chrony","timezone":"UTC","synchronized":true,"managedServers":["a.example"],"offsetMs":1.5,"changed":[]}` + "\n"
	st, err := parseResult(out)
	if err != nil || !st.OK || st.Daemon != "chrony" || st.Synchronized == nil || !*st.Synchronized || st.OffsetMs == nil || *st.OffsetMs != 1.5 {
		t.Fatalf("%+v %v", st, err)
	}
	for _, bad := range []string{"", "nothing", ResultPrefix + "{", ResultPrefix + `[1]`} {
		if _, err := parseResult(bad); err == nil {
			t.Errorf("%q accepted", bad)
		}
	}
	if !strings.Contains(linuxScript, ResultPrefix[:len(ResultPrefix)-1]) {
		t.Error("the script does not use the result prefix")
	}
}

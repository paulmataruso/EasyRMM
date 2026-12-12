// Package ntpfleet keeps the time of a fleet (ADR-0086, amendment 1): the NTP policies of organizations, sites, groups
// and devices, the fleet view of every computer's time state, the sweep that brings a computer back to its policy, the
// time of Linux computers (a job of the kind linux_ntp that runs EasyRMM's own script), and the record of the requests
// the server refused for a wrong clock.
//
// A Windows computer's time state is the snapshot of ntp.status (package winmod/ntp); a Linux computer's is what its
// last linux_ntp job reported, kept in ntp_device_state.
package ntpfleet

import (
	"regexp"
	"slices"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/ntp"
)

// Policy scopes. A device is covered by the most specific enabled policy that names it.
const (
	ScopeOrganization = "organization"
	ScopeSite         = "site"
	ScopeGroup        = "group"
	ScopeDevice       = "device"
)

// Compliance says how a computer stands against its policy.
const (
	// StatusNone: no policy covers the computer.
	StatusNone = "none"
	// StatusUnknown: a policy covers it and its time state is not known yet.
	StatusUnknown = "unknown"
	StatusOK      = "compliant"
	// StatusDrift: the computer differs from the policy and the server can bring it back.
	StatusDrift = "drift"
	// StatusBlocked: the only difference is one the server will not change by itself (a manual source on a domain
	// member, a Linux computer with no chrony or timesyncd), so a person has to decide.
	StatusBlocked = "blocked"
	// StatusFailing: the server tried MaxAttempts times and the computer still differs.
	StatusFailing = "failing"
)

// Why a source is not set by the server.
const (
	SkipDomain      = "domain"
	SkipUnsupported = "unsupported"
)

// MaxAttempts is how many times in a row the sweep tries to bring a computer to its policy before it leaves it to a
// person (an apply button resets the count).
const MaxAttempts = 3

// MaxServers bounds a policy's time servers.
const MaxServers = 8

var (
	serverName   = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$`)
	linuxZone    = regexp.MustCompile(`^[A-Za-z0-9_+/-]{1,64}$`)
	windowsZone  = regexp.MustCompile(`^[A-Za-z0-9 .,()+:'/-]{1,128}$`)
	windowsFlags = ",0x9"
)

// Servers splits a policy's server list: names or IPv4 addresses, separated by spaces or commas, lower-cased, without
// duplicates. ok is false for an entry that is not a host name or address, or more than MaxServers.
func Servers(list string) (out []string, ok bool) {
	for _, f := range strings.FieldsFunc(list, func(r rune) bool { return r == ' ' || r == ',' || r == '\n' || r == '\t' }) {
		f = strings.ToLower(f)
		if !serverName.MatchString(f) {
			return nil, false
		}
		if !slices.Contains(out, f) {
			out = append(out, f)
		}
	}
	return out, len(out) <= MaxServers
}

// WindowsSource is a server list as the Windows time service takes it: each name with the flags of a client that polls
// at the special interval.
func WindowsSource(servers []string) string {
	parts := make([]string, len(servers))
	for i, s := range servers {
		parts[i] = s + windowsFlags
	}
	return strings.Join(parts, " ")
}

// windowsServers reads the NtpServer registry value ("a.example,0x9 b.example,0x8") as a set of names.
func windowsServers(v string) []string {
	var out []string
	for _, f := range strings.Fields(v) {
		name, _, _ := strings.Cut(f, ",")
		name = strings.ToLower(name)
		if name != "" && !slices.Contains(out, name) {
			out = append(out, name)
		}
	}
	return out
}

func sameSet(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for _, x := range a {
		if !slices.Contains(b, x) {
			return false
		}
	}
	return true
}

// Want is what a policy asks of one computer.
type Want struct {
	Servers   []string
	Timezone  string
	AllowDom  bool
	PolicyOff bool
}

// Have is what a computer reports, reduced to what policies compare.
type Have struct {
	Platform string
	// Known: the computer has reported its time state.
	Known    bool
	Timezone string
	// Servers are the sources the computer has configured: the Windows time service's NtpServer, or the servers
	// EasyRMM set on a Linux one.
	Servers []string
	// Guarded: a Windows computer in a domain that is not the PDC emulator.
	Guarded bool
	// Unsupported: a Linux computer with no time service EasyRMM sets.
	Unsupported bool
}

// Verdict is the comparison of one computer with its policy.
type Verdict struct {
	Status string `json:"status"`
	// NeedZone and NeedServers say what the server would change.
	NeedZone    bool `json:"needZone"`
	NeedServers bool `json:"needServers"`
	// Skip says why the servers differ and the server leaves them: SkipDomain or SkipUnsupported.
	Skip string `json:"skip,omitempty"`
}

// Compare judges a computer against its policy. attempts is how many times the sweep has tried in a row.
func Compare(w *Want, h Have, attempts int) Verdict {
	switch {
	case w == nil:
		return Verdict{Status: StatusNone}
	case !h.Known:
		return Verdict{Status: StatusUnknown}
	}
	var v Verdict
	if w.Timezone != "" && h.Timezone != w.Timezone {
		v.NeedZone = true
	}
	if len(w.Servers) > 0 {
		have := h.Servers
		if h.Platform == "windows" {
			// The names only: the flags are the service's business.
			have = windowsServers(strings.Join(h.Servers, " "))
		}
		if !sameSet(have, w.Servers) {
			switch {
			case h.Guarded && !w.AllowDom:
				v.Skip = SkipDomain
			case h.Unsupported:
				v.Skip = SkipUnsupported
			default:
				v.NeedServers = true
			}
		}
	}
	switch {
	case !v.NeedZone && !v.NeedServers && v.Skip == "":
		v.Status = StatusOK
	case !v.NeedZone && !v.NeedServers:
		v.Status = StatusBlocked
	case attempts >= MaxAttempts:
		v.Status = StatusFailing
	default:
		v.Status = StatusDrift
	}
	return v
}

// WindowsHave reduces an ntp.status snapshot.
func WindowsHave(st ntp.Status) Have {
	return Have{
		Platform: "windows", Known: true, Timezone: st.Timezone.ID,
		Servers: []string{st.Config.NTPServer}, Guarded: st.Domain.Guarded(),
	}
}

// LinuxStatus is what linuxntp.sh reports.
type LinuxStatus struct {
	OK           bool     `json:"ok"`
	Action       string   `json:"action"`
	Code         string   `json:"code"`
	Error        string   `json:"error"`
	Daemon       string   `json:"daemon"`
	Timezone     string   `json:"timezone"`
	Synchronized *bool    `json:"synchronized"`
	NTPEnabled   *bool    `json:"ntpEnabled"`
	Source       string   `json:"source"`
	Managed      []string `json:"managedServers"`
	OffsetMs     *float64 `json:"offsetMs"`
	Stratum      *int     `json:"stratum"`
	SystemUTC    string   `json:"systemTimeUtc"`
	Changed      []string `json:"changed"`
}

// LinuxHave reduces a Linux report.
func LinuxHave(st LinuxStatus) Have {
	return Have{
		Platform: "linux", Known: true, Timezone: st.Timezone, Servers: st.Managed,
		Unsupported: st.Daemon != "chrony" && st.Daemon != "timesyncd",
	}
}

// ValidServers checks a policy's or a request's server list.
func ValidServers(list string) ([]string, bool) { return Servers(list) }

// ValidLinuxZone says whether name is shaped like a time zone name of a Linux computer.
func ValidLinuxZone(name string) bool { return linuxZone.MatchString(name) }

// ValidWindowsZone says whether id is shaped like a Windows time zone ID. The computer checks it against its own list.
func ValidWindowsZone(id string) bool { return windowsZone.MatchString(id) }

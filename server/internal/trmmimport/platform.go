package trmmimport

import (
	"regexp"
	"strconv"
	"strings"
)

// Sorting TRMM's computers (ADR-0123, section 3). EasyRMM's agent runs on
// Windows 10 and Windows Server 2016 and later, amd64 or arm64 (install.ps1
// refuses a Windows older than 10.0 and any other processor), and on Linux
// with systemd. TRMM also runs on older and 32-bit Windows and on macOS:
// those stay on TRMM.

// Sort is how an import sorts a computer.
type Sort string

// Sorts.
const (
	SortCanMove   Sort = "can_move"
	SortAlready   Sort = "already"
	SortStays     Sort = "stays"
	SortOffline   Sort = "offline"
	SortNeedsLook Sort = "needs_look"
)

// Reasons for Stays, Needs a look and Offline.
const (
	ReasonMacOS           = "macos"
	ReasonOlderWindows    = "older_windows"
	ReasonWindows32       = "windows_32bit"
	ReasonWindowsArch     = "windows_processor"
	ReasonUnknownPlatform = "unknown_platform"
	ReasonUnknownWindows  = "unknown_windows_version"
	ReasonDuplicateSerial = "duplicate_serial"
	ReasonJunkSerial      = "junk_serial"
	ReasonHostTwoSites    = "hostname_in_two_sites"
	ReasonPipeInName      = "pipe_in_name"
	ReasonOffline         = "offline"
	ReasonOverdue         = "overdue"
)

// Platforms the installer is sent for.
const (
	PlatformWindows = "windows"
	PlatformLinux   = "linux"
)

var windowsBuild = regexp.MustCompile(`\(build (\d+)`)

// windows10Build is Windows 10's first build; Windows Server 2016 is 14393.
const windows10Build = 10240

// Movable says whether a computer TRMM describes by plat, goarch and its
// operating system's text can run EasyRMM's agent: the platform its
// installer is for, or the reason it cannot, and whether that reason is one
// for a person to look at (an operating system EasyRMM does not recognize)
// rather than one that keeps it on TRMM.
func Movable(plat, goarch, osText string) (platform, reason string, look bool) {
	p := strings.ToLower(strings.TrimSpace(plat))
	arch := strings.ToLower(strings.TrimSpace(goarch))
	text := strings.ToLower(osText)
	switch p {
	case "linux":
		return PlatformLinux, "", false
	case "darwin", "macos":
		return "", ReasonMacOS, false
	case "windows":
	default:
		return "", ReasonUnknownPlatform, true
	}
	switch {
	case strings.Contains(text, "32 bit") || strings.Contains(text, "32-bit"):
		return "", ReasonWindows32, false
	case strings.Contains(text, "64 bit") || strings.Contains(text, "64-bit"):
		if arch == "arm" || arch == "386" {
			// A 32-bit TRMM agent on 64-bit Windows: the installer reads the
			// machine's processor, not the agent's.
			arch = ""
		}
	}
	switch arch {
	case "", "amd64", "arm64":
	case "386":
		return "", ReasonWindows32, false
	default:
		return "", ReasonWindowsArch, false
	}
	if m := windowsBuild.FindStringSubmatch(text); m != nil {
		if b, err := strconv.Atoi(m[1]); err == nil {
			if b < windows10Build {
				return "", ReasonOlderWindows, false
			}
			return PlatformWindows, "", false
		}
	}
	for _, old := range []string{"windows xp", "vista", "windows 7", "windows 8", "server 2003", "server 2008", "server 2012"} {
		if strings.Contains(text, old) {
			return "", ReasonOlderWindows, false
		}
	}
	for _, ok := range []string{"windows 10", "windows 11", "server 2016", "server 2019", "server 2022", "server 2025"} {
		if strings.Contains(text, ok) {
			return PlatformWindows, "", false
		}
	}
	return "", ReasonUnknownWindows, true
}

// placeholders are what firmware vendors leave in a serial they never filled
// (the agent's inventory drops the same ones).
var placeholders = map[string]bool{
	"TO BE FILLED BY O.E.M.": true, "DEFAULT STRING": true, "SYSTEM SERIAL NUMBER": true, "SYSTEM PRODUCT NAME": true,
	"SYSTEM MANUFACTURER": true, "NOT SPECIFIED": true, "NOT APPLICABLE": true, "NONE": true, "N/A": true, "NA": true,
	"0123456789": true, "123456789": true, "OEM": true, "O.E.M.": true, "CHASSIS SERIAL NUMBER": true, "INVALID": true,
	"SERIAL": true, "UNKNOWN": true, "NULL": true, "TBD": true,
}

// NormalSerial is a serial as EasyRMM compares it: upper case, its spaces
// squeezed.
func NormalSerial(s string) string {
	return strings.ToUpper(strings.Join(strings.Fields(s), " "))
}

// JunkSerial says whether a serial says nothing about the machine: empty, a
// vendor's placeholder, too short, or one character repeated.
func JunkSerial(s string) bool {
	n := NormalSerial(s)
	if len(n) < 4 || placeholders[n] || strings.Contains(n, "O.E.M") || strings.Contains(n, "TO BE FILLED") {
		return true
	}
	return strings.Count(n, n[:1]) == len(n)
}

// NormalHost is a host name as EasyRMM compares it: its first label, in
// lower case. TRMM keeps the computer's short name; an agent may report the
// full one.
func NormalHost(s string) string {
	s = strings.ToLower(strings.TrimSpace(s))
	if i := strings.IndexByte(s, '.'); i > 0 {
		s = s[:i]
	}
	return s
}

// statusReason is the reason TRMM's own status gives for Offline in TRMM, or
// "" for a computer TRMM has online (or does not say).
func statusReason(status string) string {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "offline":
		return ReasonOffline
	case "overdue":
		return ReasonOverdue
	}
	return ""
}

// sortInput is what the sort of one computer depends on.
type sortInput struct {
	plat, goarch, osText, hostname, serial, status string
	// already: a device of its EasyRMM site has its serial and host name.
	already bool
	// duplicateSerial: another computer of the import has its serial;
	// hostTwoSites: a computer of another of the import's sites has its name.
	duplicateSerial, hostTwoSites bool
}

// sortComputer sorts one computer: Stays on TRMM before Already in EasyRMM,
// before Needs a look, before Offline in TRMM, before Can move.
func sortComputer(in sortInput) (Sort, string) {
	if _, reason, look := Movable(in.plat, in.goarch, in.osText); reason != "" {
		if look {
			return SortNeedsLook, reason
		}
		return SortStays, reason
	}
	if in.already {
		return SortAlready, ""
	}
	switch {
	case strings.Contains(in.hostname, "|"):
		return SortNeedsLook, ReasonPipeInName
	case JunkSerial(in.serial):
		return SortNeedsLook, ReasonJunkSerial
	case in.duplicateSerial:
		return SortNeedsLook, ReasonDuplicateSerial
	case in.hostTwoSites:
		return SortNeedsLook, ReasonHostTwoSites
	}
	if r := statusReason(in.status); r != "" {
		return SortOffline, r
	}
	return SortCanMove, ""
}

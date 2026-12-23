// Package oslife answers when an operating system stops getting security
// updates, from a table shipped with the server (ADR-0118). A release of the
// server updates the table; each row says where it came from and when.
package oslife

import (
	_ "embed"
	"encoding/json"
	"strconv"
	"strings"
)

// Row is one operating system release in the table.
type Row struct {
	Product   string `json:"product"`
	Cycle     string `json:"cycle"`
	Label     string `json:"label"`
	EOL       string `json:"eol"`
	Source    string `json:"source"`
	Retrieved string `json:"retrieved"`
}

//go:embed table.json
var raw []byte

var table, byKey = load()

func load() (t struct {
	Retrieved string `json:"retrieved"`
	Rows      []Row  `json:"rows"`
}, m map[string]Row) {
	if err := json.Unmarshal(raw, &t); err != nil {
		panic("oslife: table.json: " + err.Error())
	}
	m = make(map[string]Row, len(t.Rows))
	for _, r := range t.Rows {
		m[r.Product+" "+r.Cycle] = r
	}
	return t, m
}

// TableDate is the day the table was last brought up to date.
func TableDate() string { return table.Retrieved }

// Rows is the whole table.
func Rows() []Row { return table.Rows }

// OS is what a computer reported of its operating system.
type OS struct {
	// ID is os-release's ID on Linux, "windows" on Windows.
	ID string
	// Name is the product name, "Windows 11 Pro 24H2" or os-release's
	// PRETTY_NAME.
	Name string
	// Version is os-release's VERSION_ID on Linux.
	Version string
	// Kernel is the build number on Windows, "26100.1234".
	Kernel string
}

// States of an answer, the words asset fields use.
const (
	StateReported    = "reported"
	StateUnknown     = "unknown"
	StateUnsupported = "unsupported"
)

// Answer is what the table says of a computer's operating system.
type Answer struct {
	State string
	// Row is the matched release when State is StateReported.
	Row    Row
	Reason string
}

// rolling are the distributions that have no releases to end.
var rolling = map[string]bool{"arch": true, "manjaro": true, "opensuse-tumbleweed": true, "gentoo": true, "void": true, "endeavouros": true}

// Lookup finds the release a computer runs.
func Lookup(o OS) Answer {
	id := strings.ToLower(strings.TrimSpace(o.ID))
	switch {
	case id == "":
		return Answer{State: StateUnknown, Reason: "The agent has not reported the operating system."}
	case rolling[id]:
		return Answer{State: StateUnsupported, Reason: "A rolling release has no end of support date."}
	}
	key := ""
	major, _, _ := strings.Cut(o.Version, ".")
	switch id {
	case "windows":
		key = windowsKey(o)
	case "ubuntu", "sles", "opensuse-leap", "linuxmint":
		key = id + " " + o.Version
	case "debian", "rhel", "almalinux", "rocky", "fedora", "ol", "amzn":
		key = id + " " + major
	case "centos":
		key = "centos " + major
		if strings.Contains(strings.ToLower(o.Name), "stream") {
			key = "centos-stream " + major
		}
	case "alpine":
		parts := strings.Split(o.Version, ".")
		if len(parts) >= 2 {
			key = "alpine " + parts[0] + "." + parts[1]
		}
	case "macos", "darwin":
		key = "macos " + major
		if major == "10" {
			parts := strings.Split(o.Version, ".")
			if len(parts) >= 2 {
				key = "macos " + parts[0] + "." + parts[1]
			}
		}
	default:
		return Answer{State: StateUnsupported, Reason: "The lifecycle table does not cover this operating system."}
	}
	if r, ok := byKey[key]; ok {
		return Answer{State: StateReported, Row: r}
	}
	return Answer{State: StateUnknown, Reason: "This release is not in the lifecycle table dated " + table.Retrieved + "."}
}

// windowsKey tells a Windows computer's release from its build, and the
// servicing track of a client from its edition.
func windowsKey(o OS) string {
	build, _, _ := strings.Cut(o.Kernel, ".")
	if _, err := strconv.Atoi(build); err != nil {
		return ""
	}
	name := strings.ToLower(o.Name)
	if strings.Contains(name, "server") {
		return "windows-server " + build
	}
	lts := strings.Contains(name, "ltsc") || strings.Contains(name, "ltsb")
	track := "w"
	switch {
	case lts && strings.Contains(name, "iot"):
		track = "iot-lts"
	case lts:
		track = "e-lts"
	case strings.Contains(name, "enterprise") || strings.Contains(name, "education"):
		track = "e"
	}
	// Releases whose long-term edition has no IoT row of its own, or no
	// long-term row at all, fall back to the nearest track.
	for _, t := range []string{track, strings.TrimPrefix(track, "iot-"), "e"} {
		if t == "lts" {
			t = "e-lts"
		}
		if _, ok := byKey["windows "+build+"-"+t]; ok {
			return "windows " + build + "-" + t
		}
		if track == "w" {
			break
		}
	}
	return "windows " + build + "-" + track
}

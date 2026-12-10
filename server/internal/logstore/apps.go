package logstore

import (
	"regexp"
	"strings"
)

// Sources and applications (ADR-0060 amendment). A source is named
// "<os>.<name>[.<kind>]": "windows.security" and "linux.auth" are the system
// sources the collector always reads; any other name of those two operating
// systems is an application ("linux.nginx", "linux.nginx.access",
// "windows.iis"), which the collector found installed or an organization
// added. An organization's own source ("custom.<name>") is an application by its name.

// systemSources are the sources that are not applications.
var systemSources = map[string]bool{
	"windows.security": true, "windows.system": true, "windows.application": true, "windows.defender": true,
	"windows.powershell": true, "windows.sysmon": true, "windows.rdp": true, "windows.wmi": true, "windows.hyperv": true,
	"linux.auth": true, "linux.audit": true, "linux.system": true, "linux.av": true, "linux.file": true,
}

var appRE = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]{0,31}$`)

// SourceOS is the operating system a source comes from, "windows" or "linux",
// or "" for a custom source named otherwise.
func SourceOS(source string) string {
	switch {
	case strings.HasPrefix(source, "windows."):
		return "windows"
	case strings.HasPrefix(source, "linux."):
		return "linux"
	}
	return ""
}

// SourceApp is the application a source reads, or "" for a system source.
func SourceApp(source string) string {
	if systemSources[source] {
		return ""
	}
	if os := SourceOS(source); os != "" {
		app, _, _ := strings.Cut(strings.TrimPrefix(source, os+"."), ".")
		return app
	}
	// An organization's own source, "custom.<name>", is an application of that name.
	app, _, _ := strings.Cut(strings.TrimPrefix(source, "custom."), ".")
	return app
}

// matchSource says whether a source passes the query's operating system and
// application filters.
func (q *FleetQuery) matchSource(source string) bool {
	if len(q.Sources) > 0 && !contains(q.Sources, source) {
		return false
	}
	if q.OS != "" && SourceOS(source) != q.OS {
		return false
	}
	if len(q.Apps) > 0 && !contains(q.Apps, SourceApp(source)) {
		return false
	}
	return true
}

func contains(list []string, s string) bool {
	for _, v := range list {
		if v == s {
			return true
		}
	}
	return false
}

// appPattern is the regular expression of the sources of the applications:
// the application is the second part of "<os>.<app>" or the first of a custom
// source's name. Names were checked by appRE, so nothing in it needs quoting.
func appPattern(apps []string) string {
	alt := strings.Join(apps, "|")
	return `^((windows|linux|custom)\.)?(` + alt + `)(\.|$)`
}

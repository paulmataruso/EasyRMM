package devices

import "strings"

// Kind is a device's kind: what someone set, else what the agent
// reported, else what its operating system's description says; "" when none
// of them does (ADR-0053).
func Kind(set, reported *string, osDescription, platform string) string {
	for _, p := range []*string{set, reported} {
		if p != nil && (*p == "server" || *p == "workstation") {
			return *p
		}
	}
	switch platform {
	case "windows":
		if strings.Contains(strings.ToLower(osDescription), "windows server") {
			return "server"
		}
		return "workstation"
	case "linux":
		return "server"
	case "macos":
		return "workstation"
	}
	if strings.Contains(strings.ToLower(osDescription), "windows server") {
		return "server"
	}
	return ""
}

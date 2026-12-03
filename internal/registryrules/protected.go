package registryrules

import "strings"

// protectedRules are the keys whose writes need step-up and the device's
// name typed (ADR-0067, Protected paths, for writes): the key and everything
// under it. Each is a path of the physical HKLM hive, with the 32-bit nodes
// removed; a control set is written as "*".
var protectedRules = [][]string{
	{"SYSTEM", "*", "Services"},
	{"SYSTEM", "*", "Control"},
	{"BCD00000000"},
	{"SOFTWARE", "Microsoft", "Windows NT", "CurrentVersion", "Winlogon"},
	{"SOFTWARE", "Microsoft", "Windows NT", "CurrentVersion", "Image File Execution Options"},
	{"SOFTWARE", "Microsoft", "Windows NT", "CurrentVersion", "SilentProcessExit"},
	{"SOFTWARE", "Microsoft", "Windows NT", "CurrentVersion", "Windows"},
	{"SOFTWARE", "Microsoft", "Windows", "CurrentVersion", "Run"},
	{"SOFTWARE", "Microsoft", "Windows", "CurrentVersion", "RunOnce"},
	{"SOFTWARE", "Microsoft", "Windows", "CurrentVersion", "RunOnceEx"},
	{"SOFTWARE", "Microsoft", "Active Setup", "Installed Components"},
	{"SOFTWARE", "Classes", "CLSID"},
	{"SOFTWARE", "Microsoft", "AMSI", "Providers"},
	{"SOFTWARE", "Microsoft", "Netsh"},
	{"SOFTWARE", "Microsoft", "Cryptography", "OID"},
	{"SOFTWARE", "Microsoft", "Windows", "CurrentVersion", "WINEVT", "Channels"},
	{"SOFTWARE", "Microsoft", "Windows Defender"},
	{"SOFTWARE", "Microsoft", "Windows Advanced Threat Protection"},
}

// protectedUserRules are the same for a user's hive, below HKU\<SID>.
var protectedUserRules = [][]string{
	{"Software", "Microsoft", "Windows", "CurrentVersion", "Run"},
	{"Software", "Microsoft", "Windows", "CurrentVersion", "RunOnce"},
	{"Software", "Microsoft", "Windows", "CurrentVersion", "RunOnceEx"},
}

func hasPattern(names, pattern []string) bool {
	if len(names) < len(pattern) {
		return false
	}
	for i, p := range pattern {
		if p == "*" {
			if !isControlSet(names[i]) {
				return false
			}
			continue
		}
		if !Equal(names[i], p) {
			return false
		}
	}
	return true
}

// Protected says whether writing at a key needs step-up and the device's
// name typed, and why; "" if it does not. deleting is a key being deleted,
// which also protects a key one or two levels under a hive's root. The names
// are checked in every spelling: HKCR and HKCC resolve to their physical
// keys, and the 32-bit nodes are removed.
func Protected(h Hive, names []string, deleting bool) string {
	h, names = Resolve(h, names)
	for _, n := range names {
		if Equal(n, "Policies") {
			return "Group Policy and device management write under Policies and set edits back"
		}
	}
	switch h {
	case HKLM:
		c := canonical(names)
		for _, r := range protectedRules {
			if hasPattern(c, r) {
				return "Windows start-up, services, security or code-loading settings (" + strings.Join(r, `\`) + ")"
			}
		}
	case HKU:
		if len(names) >= 1 {
			if len(names[0]) > len("_Classes") && Equal(names[0][len(names[0])-len("_Classes"):], "_Classes") && hasPattern(names[1:], []string{"CLSID"}) {
				return "COM class registrations of a user"
			}
			for _, r := range protectedUserRules {
				if hasPattern(names[1:], r) {
					return "Windows start-up settings of a user (" + strings.Join(r, `\`) + ")"
				}
			}
		}
	}
	if deleting && len(names) >= 1 && len(names) <= 2 {
		return "a key one or two levels under a hive's root"
	}
	return ""
}

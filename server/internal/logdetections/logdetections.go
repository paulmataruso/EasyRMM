// Package logdetections is the fixed set of detections that turn collected
// log events into alerts (ADR-0060, Detections): what each one matches, how
// its alerts are counted and what a new installation starts with. It is the
// one place that knows an event's shape for a detection. The log store tests
// an event against it as the event arrives; alert policies of kind "log" name
// a detection by key.
//
// A rule language is a later ADR: nothing here is configured, only turned on
// or off, given a severity or, for a counted detection, a threshold.
package logdetections

import (
	"regexp"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// Mode is how a detection's matches become alerts.
type Mode string

const (
	// PerEvent opens an alert for each match: each log cleared is worth a
	// look.
	PerEvent Mode = "per_event"
	// Sticky opens one alert and counts further matches into it until it is
	// resolved or a week passes without one.
	Sticky Mode = "sticky"
	// Counted is Sticky, but opens only when a policy's threshold of matches
	// fall within its minutes, counted by the events' own times.
	Counted Mode = "counted"
)

// Detection keys.
const (
	LogCleared         = "log_cleared"
	AuditPolicyChanged = "audit_policy_changed"
	MalwareFound       = "malware_found"
	ProtectionOff      = "protection_off"
	TamperBlocked      = "tamper_blocked"
	PrivilegedGroup    = "privileged_group"
	FailedSignins      = "failed_signins"
	SudoRefused        = "sudo_refused"
	AccountCreated     = "account_created"
	AccountLocked      = "account_locked"
	ServiceInstalled   = "service_installed"
	HyperVVMCrashed    = "hyperv_vm_crashed"
)

// Def is one detection.
type Def struct {
	Key         string
	Name        string
	Description string
	// What is the alert's text: "Defender protection was turned off".
	What     string
	Severity string
	// On says whether the shared default policy starts on.
	On   bool
	Mode Mode
	// Threshold and Minutes are a counted detection's defaults.
	Threshold, Minutes int
	match              func(source string, e logblock.Event) bool
}

// Defs lists the detections in the order the console shows them.
var Defs = []Def{
	{Key: LogCleared, Name: "Log cleared", Severity: "critical", On: true, Mode: PerEvent,
		Description: "A Windows event log was cleared (Security 1102, System 104), by someone outside EasyRMM.",
		What:        "An event log was cleared", match: matchLogCleared},
	{Key: AuditPolicyChanged, Name: "Audit policy changed", Severity: "warning", On: true, Mode: Sticky,
		Description: "The audit policy changed (Windows 4719, auditd CONFIG_CHANGE). Changes EasyRMM made itself are shown in the logs and raise no alert.",
		What:        "The audit policy was changed", match: matchAuditPolicy},
	{Key: MalwareFound, Name: "Malware found", Severity: "critical", On: true, Mode: Sticky,
		Description: "Microsoft Defender found or acted on malware (1006, 1015, 1116, 1117), or ClamAV or Defender for Endpoint on Linux found a threat.",
		What:        "Malware was found", match: matchMalware},
	{Key: ProtectionOff, Name: "Protection turned off", Severity: "critical", On: true, Mode: Sticky,
		Description: "Microsoft Defender's protection was turned off or its settings weakened (5001, 5010, 5012). Changes EasyRMM made itself raise no alert.",
		What:        "Defender protection was turned off", match: matchIDs("windows.defender", "5001", "5010", "5012")},
	{Key: TamperBlocked, Name: "Tamper Protection blocked a change", Severity: "warning", On: true, Mode: Sticky,
		Description: "Something tried to change a setting Tamper Protection guards (Defender 5013).",
		What:        "Tamper Protection blocked a change", match: matchIDs("windows.defender", "5013")},
	{Key: PrivilegedGroup, Name: "Privileged group changed", Severity: "warning", On: true, Mode: Sticky,
		Description: "Someone was added to Administrators, Domain Admins, Enterprise Admins or Schema Admins (4728, 4732, 4756), or to sudo or wheel on Linux.",
		What:        "A member was added to a privileged group", match: matchPrivilegedGroup},
	{Key: FailedSignins, Name: "Failed sign-ins", Severity: "warning", On: true, Mode: Counted, Threshold: 20, Minutes: 10,
		Description: "At least this many failed sign-ins (Windows 4625, SSH failures) on one computer within the minutes set.",
		What:        "Failed sign-ins", match: matchFailedSignin},
	{Key: SudoRefused, Name: "Sudo refused", Severity: "warning", On: true, Mode: Sticky,
		Description: "sudo refused a command or a user.",
		What:        "sudo refused a command", match: matchSudoRefused},
	{Key: AccountCreated, Name: "Account created", Severity: "warning", Mode: Sticky,
		Description: "A user account was created (4720, auditd ADD_USER).",
		What:        "An account was created", match: matchAccountCreated},
	{Key: AccountLocked, Name: "Account locked out", Severity: "warning", Mode: Sticky,
		Description: "An account was locked out (4740).",
		What:        "An account was locked out", match: matchIDs("windows.security", "4740")},
	{Key: ServiceInstalled, Name: "Service installed", Severity: "warning", Mode: Sticky,
		Description: "A service was installed (7045, 4697). Software installs do this too.",
		What:        "A service was installed", match: matchServiceInstalled},
	// Off until proven on a real host (ADR-0099); the alert text names no machine.
	{Key: HyperVVMCrashed, Name: "Hyper-V virtual machine crashed", Severity: "warning", Mode: Sticky,
		Description: "A virtual machine was reset after a triple fault (18560) or its guest reported a fatal error (18590). Off until proven on a real host.",
		What:        "A virtual machine crashed or was reset", match: matchHyperVCrash},
}

// ByKey returns a detection.
func ByKey(key string) (Def, bool) {
	for _, d := range Defs {
		if d.Key == key {
			return d, true
		}
	}
	return Def{}, false
}

// Valid says whether key names a detection.
func Valid(key string) bool { _, ok := ByKey(key); return ok }

// Matches returns the keys of the detections an event of source matches.
func Matches(source string, e logblock.Event) []string {
	var out []string
	for _, d := range Defs {
		if d.match(source, e) {
			out = append(out, d.Key)
		}
	}
	return out
}

// The writers of the log-cleared and service-installed events. An event of
// another provider with the same number is not one of them.
const (
	eventlogProvider = "Microsoft-Windows-Eventlog"
	serviceProvider  = "Service Control Manager"
)

func matchIDs(source string, ids ...string) func(string, logblock.Event) bool {
	return func(s string, e logblock.Event) bool {
		if s != source {
			return false
		}
		for _, id := range ids {
			if e.ID == id {
				return true
			}
		}
		return false
	}
}

func matchLogCleared(source string, e logblock.Event) bool {
	switch source {
	case "windows.security":
		return e.ID == "1102" && e.Fields["provider"] == eventlogProvider
	case "windows.system":
		return e.ID == "104" && e.Fields["provider"] == eventlogProvider
	}
	return false
}

func matchAuditPolicy(source string, e logblock.Event) bool {
	return (source == "windows.security" && e.ID == "4719") || (source == "linux.audit" && e.ID == "CONFIG_CHANGE")
}

func matchMalware(source string, e logblock.Event) bool {
	switch source {
	case "windows.defender":
		return e.ID == "1006" || e.ID == "1015" || e.ID == "1116" || e.ID == "1117"
	case "linux.av":
		// ClamAV: "/path: Eicar-Test-Signature FOUND". Defender for
		// Endpoint: "threat detected".
		m := strings.ToLower(strings.TrimSpace(e.Message))
		return strings.HasSuffix(m, " found") || strings.Contains(m, "threat detected") || strings.Contains(m, "malware detected")
	}
	return false
}

// privilegedSID says whether a SID is Administrators, or the Domain Admins,
// Schema Admins or Enterprise Admins of a domain.
func privilegedSID(sid string) bool {
	if sid == "S-1-5-32-544" {
		return true
	}
	if !strings.HasPrefix(sid, "S-1-5-21-") {
		return false
	}
	for _, rid := range []string{"-512", "-518", "-519"} {
		if strings.HasSuffix(sid, rid) {
			return true
		}
	}
	return false
}

// sudoGroup finds "add 'bob' to group 'sudo'" (gpasswd, usermod) and
// "Adding user `bob' to group `sudo'" (adduser).
var sudoGroup = regexp.MustCompile(`(?i)to (?:shadow )?group ['"\x60](sudo|wheel)['"\x60]`)

func matchPrivilegedGroup(source string, e logblock.Event) bool {
	switch source {
	case "windows.security":
		return (e.ID == "4728" || e.ID == "4732" || e.ID == "4756") && privilegedSID(e.Fields["TargetSid"])
	case "linux.auth":
		switch e.Fields["identifier"] {
		case "gpasswd", "usermod", "useradd", "adduser":
			return sudoGroup.MatchString(e.Message)
		}
	}
	return false
}

func matchFailedSignin(source string, e logblock.Event) bool {
	switch source {
	case "windows.security":
		return e.ID == "4625"
	case "linux.auth":
		if e.Fields["identifier"] != "sshd" {
			return false
		}
		m := e.Message
		return strings.HasPrefix(m, "Failed ") || strings.HasPrefix(m, "Invalid user ") || strings.Contains(m, "authentication failure")
	}
	return false
}

func matchSudoRefused(source string, e logblock.Event) bool {
	if source != "linux.auth" || e.Fields["identifier"] != "sudo" {
		return false
	}
	m := e.Message
	return strings.Contains(m, "NOT in sudoers") || strings.Contains(m, "command not allowed") ||
		strings.Contains(m, "user NOT authorized") || strings.Contains(m, "incorrect password attempt")
}

// consoleAccount is the name of a temporary Hyper-V console account (ADR-0104 amendment): the agent makes one per console session
// and removes it at the end.
var consoleAccount = regexp.MustCompile(`^EasyRMM-C-[0-9a-f]{8}$`)

// isConsoleAccountCreation says a 4720 is the agent making a console's temporary account: the name has the agent's shape and the
// creator is the SYSTEM logon (0x3e7) the agent runs as. A person creating an account with that name is not excused.
func isConsoleAccountCreation(e logblock.Event) bool {
	return consoleAccount.MatchString(e.Fields["TargetUserName"]) && strings.EqualFold(e.Fields["SubjectLogonId"], "0x3e7")
}

func matchAccountCreated(source string, e logblock.Event) bool {
	if source == "windows.security" && e.ID == "4720" {
		return !isConsoleAccountCreation(e)
	}
	return source == "linux.audit" && e.ID == "ADD_USER"
}

func matchServiceInstalled(source string, e logblock.Event) bool {
	return (source == "windows.system" && e.ID == "7045" && e.Fields["provider"] == serviceProvider) ||
		(source == "windows.security" && e.ID == "4697")
}

// hyperVWorkerProvider writes 18560 and 18590. The VMMS provider uses other
// numbers, and the same number from another provider is not a crash.
const hyperVWorkerProvider = "Microsoft-Windows-Hyper-V-Worker"

func matchHyperVCrash(source string, e logblock.Event) bool {
	return source == "windows.hyperv" && (e.ID == "18560" || e.ID == "18590") && e.Fields["provider"] == hyperVWorkerProvider
}

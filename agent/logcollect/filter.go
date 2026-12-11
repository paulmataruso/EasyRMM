package logcollect

import (
	"strings"

	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// Filter is a source's default filter (ADR-0060, What is collected): which
// events of the source are worth keeping. The computer's own log keeps the rest.
type Filter struct {
	// All keeps every event.
	All bool
	// Codes are the event codes kept.
	Codes map[string]bool
	// FailureOnly are codes kept only when the event is an audit failure
	// (level warn or error).
	FailureOnly map[string]bool
	// MinLevel keeps every event of this level or worse, whatever its code.
	MinLevel string
	// Not are codes dropped even where All is set.
	Not map[string]bool
	// KeepIf keeps an event for which it is true, whatever its code.
	KeepIf func(logblock.Event) bool
	// Drop is a last test: an event for which it is true is dropped.
	Drop func(logblock.Event) bool
}

func set(codes ...string) map[string]bool {
	m := make(map[string]bool, len(codes))
	for _, c := range codes {
		m[c] = true
	}
	return m
}

func levelRank(l string) int {
	switch l {
	case "error":
		return 3
	case "warn":
		return 2
	case "info":
		return 1
	}
	return 0
}

// Keep says whether the filter keeps an event.
func (f Filter) Keep(e logblock.Event) bool {
	if f.Not[e.ID] || (f.Drop != nil && f.Drop(e)) {
		return false
	}
	switch {
	case f.All, f.Codes[e.ID], f.KeepIf != nil && f.KeepIf(e):
		return true
	case f.FailureOnly[e.ID]:
		return levelRank(e.Level) >= 2
	case f.MinLevel != "":
		return levelRank(e.Level) >= levelRank(f.MinLevel)
	}
	return false
}

// systemAccounts are the accounts whose sign-ins are left out: a domain
// controller or file server records one for every computer that touches it.
func systemAccount(name string) bool {
	n := strings.ToUpper(name)
	return n == "SYSTEM" || n == "LOCAL SERVICE" || n == "NETWORK SERVICE" || n == "ANONYMOUS LOGON" ||
		strings.HasPrefix(n, "DWM-") || strings.HasPrefix(n, "UMFD-")
}

// securityDrop leaves out the sign-ins ADR-0060 names: system accounts, a
// service's sign-in (type 5) and a computer account's (HOST$) network sign-in.
func securityDrop(e logblock.Event) bool {
	switch e.ID {
	case "4624":
		user := e.Fields["TargetUserName"]
		return systemAccount(user) || e.Fields["LogonType"] == "5" ||
			(e.Fields["LogonType"] == "3" && strings.HasSuffix(user, "$"))
	case "4672":
		return systemAccount(e.Fields["SubjectUserName"])
	}
	return false
}

// DefaultFilters are the filters of the built-in sources.
var DefaultFilters = map[string]Filter{
	"windows.security": {
		// 1102 (log cleared), and the events of the audit table.
		Codes: set("1102", "4741", "4742", "4743", "4782", "4793", "4727", "4728", "4729", "4730", "4731", "4732", "4733", "4734",
			"4735", "4737", "4754", "4755", "4756", "4757", "4758", "4720", "4722", "4723", "4724", "4725", "4726", "4738", "4740",
			"4765", "4766", "4767", "4780", "4781", "4794", "6416", "4688", "5136", "5137", "5138", "5139", "5141", "4625", "4624",
			"4648", "4647", "4778", "4779", "4800", "4801", "4672", "4964", "5142", "5143", "5144", "4698", "4699", "4700", "4701",
			"4702", "4719", "4906", "4912", "4706", "4707", "4713", "4716", "4739", "4704", "4705", "4946", "4947", "4948", "5024",
			"5025", "5030", "5034", "5035", "5037", "4608", "4616", "4610", "4611", "4614", "4622", "4697", "4612", "4615", "4618", "5038"),
		FailureOnly: set("4776", "4768", "4771", "4769", "4662"),
		Drop:        securityDrop,
	},
	"windows.system": {
		MinLevel: "error",
		Codes:    set("104", "1074", "6005", "6006", "6008", "7040", "7045"),
	},
	"windows.application": {
		MinLevel: "error",
		Codes:    set("1033", "1034", "11707", "11724"),
	},
	"windows.defender": {
		Codes: set("1006", "1007", "1008", "1009", "1015", "1116", "1117", "1118", "1119", "1005", "2001", "3002",
			"5001", "5004", "5007", "5008", "5010", "5012", "5013"),
	},
	"windows.powershell": {Codes: set("4104")},
	"windows.sysmon":     {All: true, Not: set("3", "7", "10", "22")},
	"windows.rdp":        {Codes: set("21", "23", "24", "25", "39", "40", "1149")},
	"windows.wmi":        {Codes: set("5861")},
	// Hyper-V's VMMS and Worker admin logs: warnings and worse, plus the two
	// guest-crash events the hyperv_vm_crashed detection reads (18560, 18590).
	"windows.hyperv": {MinLevel: "warn", Codes: set("18560", "18590")},
	// auditd: records carrying one of EasyRMM's keys, EXECVE (whose arguments
	// the commands and jobs rules record) and the sign-in, account, audit and
	// SELinux types.
	SourceAudit: {
		Codes: set("EXECVE", "LOGIN", "USER_LOGIN", "USER_AUTH", "USER_CMD", "ADD_USER", "DEL_USER", "ADD_GROUP", "DEL_GROUP",
			"USER_MGMT", "GRP_MGMT", "USER_CHAUTHTOK", "CONFIG_CHANGE", "DAEMON_START", "DAEMON_END", "DAEMON_ABORT",
			"DAEMON_CONFIG", "DAEMON_RECONFIG", "DAEMON_ROTATE", "DAEMON_RESUME", "DAEMON_ACCEPT", "DAEMON_CLOSE", "AVC", "USER_AVC"),
		KeepIf: func(e logblock.Event) bool {
			k := e.Fields["key"]
			return strings.HasPrefix(k, "easyrmm-logs-") || strings.HasPrefix(k, "easyrmm-hardening-") || strings.HasPrefix(e.ID, "ANOM_")
		},
	},
	// Linux: auth and AV are kept whole, system from error up.
	SourceAuth:   {All: true},
	SourceAV:     {All: true},
	SourceSystem: {MinLevel: "error"},
}

// KeepEvent applies a source's default filter; a source without one (a
// custom source) keeps everything.
func KeepEvent(e logblock.Event) bool {
	if e.ID == PresenceID && e.Fields["presence"] == "1" {
		return true
	}
	f, ok := DefaultFilters[e.Source]
	return !ok || f.Keep(e)
}

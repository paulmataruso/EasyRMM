package secedit

import (
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

// Option is one choice of an enum setting.
type Option struct {
	Value int    `json:"value"`
	Label string `json:"label"`
}

// Setting is one typed setting of GptTmpl.inf the console edits: where it lives and what a value may be. Nothing outside this
// catalog is written by a typed edit; the rest of the file is kept as it is.
type Setting struct {
	ID    string `json:"id"`
	Group string `json:"group"`
	Label string `json:"label"`
	Help  string `json:"help,omitempty"`
	// Kind is "int", "bool", "enum", "text" or "principals".
	Kind string `json:"kind"`
	Unit string `json:"unit,omitempty"`
	// Step, when above 1, is what an int must be a multiple of (an event log's size is a number of 64 KB blocks).
	Step    int      `json:"step,omitempty"`
	Min     int      `json:"min,omitempty"`
	Max     int      `json:"max,omitempty"`
	Options []Option `json:"options,omitempty"`
	// Section and Key place it in the file. For a security option Section is "Registry Values", Key the registry path under
	// MACHINE\ and RegType the type code the file stores (1 text, 4 number).
	Section string `json:"-"`
	Key     string `json:"-"`
	RegType int    `json:"-"`
}

const (
	grpAccount  = "Account policy"
	grpLockout  = "Account lockout"
	grpKerberos = "Kerberos policy"
	grpRights   = "User rights"
	grpOptions  = "Security options"
	grpEventLog = "Event log"
)

// logSections are the event logs GptTmpl.inf has a section for, with the name the console shows.
var logSections = []struct{ ID, Section, Label string }{
	{"System", "System Log", "System log"},
	{"Security", "Security Log", "Security log"},
	{"Application", "Application Log", "Application log"},
}

var logRetention = []Option{{0, "Overwrite events as needed"}, {1, "Overwrite events older than the number of days"}, {2, "Do not overwrite events (clear the log by hand)"}}

// eventLogSettings are the four event log settings for each log. The file keeps the size in KB, in steps of 64.
func eventLogSettings() []Setting {
	var out []Setting
	for _, l := range logSections {
		lower := strings.ToLower(l.Label)
		out = append(out,
			Setting{ID: "EventLog" + l.ID + "MaximumLogSize", Group: grpEventLog, Label: "Maximum " + lower + " size", Help: "In steps of 64 KB.", Kind: "int", Unit: "KB", Step: 64, Min: 64, Max: 4194240, Section: l.Section, Key: "MaximumLogSize"},
			Setting{ID: "EventLog" + l.ID + "Retention", Group: grpEventLog, Label: "Retention method for the " + lower, Kind: "enum", Min: 0, Max: 2, Options: logRetention, Section: l.Section, Key: "AuditLogRetentionPeriod"},
			Setting{ID: "EventLog" + l.ID + "RetentionDays", Group: grpEventLog, Label: "Keep " + lower + " events for", Help: "Used when the retention method is to overwrite events older than a number of days.", Kind: "int", Unit: "days", Min: 1, Max: 365, Section: l.Section, Key: "RetentionDays"},
			Setting{ID: "EventLog" + l.ID + "RestrictGuest", Group: grpEventLog, Label: "Prevent local guests from accessing the " + lower, Kind: "enum", Min: 0, Max: 1, Options: onOff, Section: l.Section, Key: "RestrictGuestAccess"},
		)
	}
	return out
}

func b(id, group, label, help, section, key string) Setting {
	return Setting{ID: id, Group: group, Label: label, Help: help, Kind: "bool", Min: 0, Max: 1, Section: section, Key: key}
}

func n(id, group, label, help, unit string, lo, hi int, section, key string) Setting {
	return Setting{ID: id, Group: group, Label: label, Help: help, Kind: "int", Unit: unit, Min: lo, Max: hi, Section: section, Key: key}
}

func reg(id, label, help, path string, typ int, kind string, lo, hi int, opts ...Option) Setting {
	return Setting{ID: id, Group: grpOptions, Label: label, Help: help, Kind: kind, Min: lo, Max: hi, Options: opts, Section: "Registry Values", Key: "MACHINE\\" + path, RegType: typ}
}

var (
	onOff        = []Option{{0, "Disabled"}, {1, "Enabled"}}
	sysPolicy    = `Software\Microsoft\Windows\CurrentVersion\Policies\System\`
	lsa          = `System\CurrentControlSet\Control\Lsa\`
	lmCompat     = []Option{{0, "Send LM and NTLM responses"}, {1, "Send LM and NTLM, use NTLMv2 session security if negotiated"}, {2, "Send NTLM response only"}, {3, "Send NTLMv2 response only"}, {4, "Send NTLMv2 response only, refuse LM"}, {5, "Send NTLMv2 response only, refuse LM and NTLM"}}
	uacAdmin     = []Option{{0, "Elevate without prompting"}, {1, "Prompt for credentials on the secure desktop"}, {2, "Prompt for consent on the secure desktop"}, {3, "Prompt for credentials"}, {4, "Prompt for consent"}, {5, "Prompt for consent for non-Windows binaries"}}
	uacUser      = []Option{{0, "Automatically deny elevation requests"}, {1, "Prompt for credentials on the secure desktop"}, {3, "Prompt for credentials"}}
	anonymous    = []Option{{0, "Allow"}, {1, "Do not allow enumeration of SAM accounts and shares"}, {2, "No access without explicit anonymous permissions"}}
	ldapIntegrty = []Option{{0, "None"}, {1, "Negotiate signing"}, {2, "Require signing"}}
)

// catalog is the typed settings, in the order the console lists them.
var catalog = []Setting{
	n("MinimumPasswordAge", grpAccount, "Minimum password age", "How long a password must be kept before it can be changed. 0 allows an immediate change.", "days", 0, 998, "System Access", "MinimumPasswordAge"),
	n("MaximumPasswordAge", grpAccount, "Maximum password age", "How long a password may be kept. -1 means it never expires.", "days", -1, 999, "System Access", "MaximumPasswordAge"),
	n("MinimumPasswordLength", grpAccount, "Minimum password length", "0 allows a blank password.", "characters", 0, 128, "System Access", "MinimumPasswordLength"),
	b("PasswordComplexity", grpAccount, "Password must meet complexity requirements", "", "System Access", "PasswordComplexity"),
	n("PasswordHistorySize", grpAccount, "Enforce password history", "How many old passwords are remembered.", "passwords", 0, 24, "System Access", "PasswordHistorySize"),
	b("ClearTextPassword", grpAccount, "Store passwords using reversible encryption", "Weakens security; only for an application that needs it.", "System Access", "ClearTextPassword"),
	b("RequireLogonToChangePassword", grpAccount, "User must log on to change the password", "", "System Access", "RequireLogonToChangePassword"),
	n("LockoutBadCount", grpLockout, "Account lockout threshold", "Failed sign-ins before an account is locked. 0 never locks.", "attempts", 0, 999, "System Access", "LockoutBadCount"),
	n("LockoutDuration", grpLockout, "Account lockout duration", "-1 keeps an account locked until an administrator unlocks it.", "minutes", -1, 99999, "System Access", "LockoutDuration"),
	n("ResetLockoutCount", grpLockout, "Reset the lockout counter after", "", "minutes", 1, 99999, "System Access", "ResetLockoutCount"),
	b("EnableAdminAccount", grpAccount, "Administrator account enabled", "", "System Access", "EnableAdminAccount"),
	b("EnableGuestAccount", grpAccount, "Guest account enabled", "", "System Access", "EnableGuestAccount"),
	{ID: "NewAdministratorName", Group: grpAccount, Label: "Rename the Administrator account", Kind: "text", Max: 20, Section: "System Access", Key: "NewAdministratorName"},
	{ID: "NewGuestName", Group: grpAccount, Label: "Rename the Guest account", Kind: "text", Max: 20, Section: "System Access", Key: "NewGuestName"},
	n("MaxTicketAge", grpKerberos, "Maximum lifetime for a user ticket", "", "hours", 0, 99999, "Kerberos Policy", "MaxTicketAge"),
	n("MaxRenewAge", grpKerberos, "Maximum lifetime for a user ticket renewal", "", "days", 0, 99999, "Kerberos Policy", "MaxRenewAge"),
	n("MaxServiceAge", grpKerberos, "Maximum lifetime for a service ticket", "", "minutes", 10, 99999, "Kerberos Policy", "MaxServiceAge"),
	n("MaxClockSkew", grpKerberos, "Maximum tolerance for computer clock synchronization", "", "minutes", 0, 99999, "Kerberos Policy", "MaxClockSkew"),
	b("TicketValidateClient", grpKerberos, "Enforce user logon restrictions", "", "Kerberos Policy", "TicketValidateClient"),

	reg("EnableLUA", "User Account Control: run all administrators in Admin Approval Mode", "", sysPolicy+"EnableLUA", 4, "enum", 0, 1, onOff...),
	reg("ConsentPromptBehaviorAdmin", "User Account Control: behavior of the elevation prompt for administrators", "", sysPolicy+"ConsentPromptBehaviorAdmin", 4, "enum", 0, 5, uacAdmin...),
	reg("ConsentPromptBehaviorUser", "User Account Control: behavior of the elevation prompt for standard users", "", sysPolicy+"ConsentPromptBehaviorUser", 4, "enum", 0, 3, uacUser...),
	reg("PromptOnSecureDesktop", "User Account Control: switch to the secure desktop when prompting", "", sysPolicy+"PromptOnSecureDesktop", 4, "enum", 0, 1, onOff...),
	reg("FilterAdministratorToken", "User Account Control: Admin Approval Mode for the built-in Administrator", "", sysPolicy+"FilterAdministratorToken", 4, "enum", 0, 1, onOff...),
	reg("InactivityTimeoutSecs", "Interactive logon: machine inactivity limit", "Seconds of inactivity before the screen locks. 0 turns it off.", sysPolicy+"InactivityTimeoutSecs", 4, "int", 0, 599940),
	reg("DontDisplayLastUserName", "Interactive logon: do not display the last user name", "", sysPolicy+"DontDisplayLastUserName", 4, "enum", 0, 1, onOff...),
	reg("ShutdownWithoutLogon", "Shutdown: allow shutdown without having to log on", "", sysPolicy+"ShutdownWithoutLogon", 4, "enum", 0, 1, onOff...),
	reg("LegalNoticeCaption", "Interactive logon: message title for users attempting to log on", "", sysPolicy+"LegalNoticeCaption", 1, "text", 0, 0),
	reg("LegalNoticeText", "Interactive logon: message text for users attempting to log on", "", sysPolicy+"LegalNoticeText", 1, "text", 0, 0),
	reg("LmCompatibilityLevel", "Network security: LAN Manager authentication level", "", lsa+"LmCompatibilityLevel", 4, "enum", 0, 5, lmCompat...),
	reg("NoLMHash", "Network security: do not store LAN Manager hash values on the next password change", "", lsa+"NoLMHash", 4, "enum", 0, 1, onOff...),
	reg("RestrictAnonymous", "Network access: restrictions for anonymous users", "", lsa+"RestrictAnonymous", 4, "enum", 0, 2, anonymous...),
	reg("RestrictAnonymousSAM", "Network access: do not allow anonymous enumeration of SAM accounts", "", lsa+"RestrictAnonymousSAM", 4, "enum", 0, 1, onOff...),
	reg("EveryoneIncludesAnonymous", "Network access: let Everyone permissions apply to anonymous users", "", lsa+"EveryoneIncludesAnonymous", 4, "enum", 0, 1, onOff...),
	reg("LimitBlankPasswordUse", "Accounts: limit local account use of blank passwords to console logon only", "", lsa+"LimitBlankPasswordUse", 4, "enum", 0, 1, onOff...),
	reg("SCENoApplyLegacyAuditPolicy", "Audit: force audit policy subcategory settings to override category settings", "", lsa+"SCENoApplyLegacyAuditPolicy", 4, "enum", 0, 1, onOff...),
	reg("CrashOnAuditFail", "Audit: shut down the system immediately if unable to log security audits", "", lsa+"CrashOnAuditFail", 4, "enum", 0, 1, onOff...),
	reg("SmbClientRequireSigning", "Microsoft network client: digitally sign communications (always)", "", `System\CurrentControlSet\Services\LanmanWorkstation\Parameters\RequireSecuritySignature`, 4, "enum", 0, 1, onOff...),
	reg("SmbServerRequireSigning", "Microsoft network server: digitally sign communications (always)", "", `System\CurrentControlSet\Services\LanManServer\Parameters\RequireSecuritySignature`, 4, "enum", 0, 1, onOff...),
	reg("RequireSignOrSeal", "Domain member: digitally encrypt or sign secure channel data (always)", "", `System\CurrentControlSet\Services\Netlogon\Parameters\RequireSignOrSeal`, 4, "enum", 0, 1, onOff...),
	reg("LDAPServerIntegrity", "Domain controller: LDAP server signing requirements", "", `System\CurrentControlSet\Services\NTDS\Parameters\LDAPServerIntegrity`, 4, "enum", 1, 2, ldapIntegrty[1:]...),
	reg("CachedLogonsCount", "Interactive logon: number of previous logons to cache", "0 to 50 logons.", `Software\Microsoft\Windows NT\CurrentVersion\Winlogon\CachedLogonsCount`, 1, "int", 0, 50),
}

// Privileges are the user rights the console edits (the names the file uses) and what they say.
var Privileges = []struct{ Name, Label string }{
	{"SeNetworkLogonRight", "Access this computer from the network"},
	{"SeDenyNetworkLogonRight", "Deny access to this computer from the network"},
	{"SeInteractiveLogonRight", "Allow log on locally"},
	{"SeDenyInteractiveLogonRight", "Deny log on locally"},
	{"SeRemoteInteractiveLogonRight", "Allow log on through Remote Desktop Services"},
	{"SeDenyRemoteInteractiveLogonRight", "Deny log on through Remote Desktop Services"},
	{"SeBatchLogonRight", "Log on as a batch job"},
	{"SeDenyBatchLogonRight", "Deny log on as a batch job"},
	{"SeServiceLogonRight", "Log on as a service"},
	{"SeDenyServiceLogonRight", "Deny log on as a service"},
	{"SeBackupPrivilege", "Back up files and directories"},
	{"SeRestorePrivilege", "Restore files and directories"},
	{"SeShutdownPrivilege", "Shut down the system"},
	{"SeRemoteShutdownPrivilege", "Force shutdown from a remote system"},
	{"SeSystemtimePrivilege", "Change the system time"},
	{"SeTimeZonePrivilege", "Change the time zone"},
	{"SeTakeOwnershipPrivilege", "Take ownership of files or other objects"},
	{"SeLoadDriverPrivilege", "Load and unload device drivers"},
	{"SeDebugPrivilege", "Debug programs"},
	{"SeSecurityPrivilege", "Manage auditing and security log"},
	{"SeAuditPrivilege", "Generate security audits"},
	{"SeImpersonatePrivilege", "Impersonate a client after authentication"},
	{"SeCreateGlobalPrivilege", "Create global objects"},
	{"SeCreateTokenPrivilege", "Create a token object"},
	{"SeAssignPrimaryTokenPrivilege", "Replace a process level token"},
	{"SeIncreaseQuotaPrivilege", "Adjust memory quotas for a process"},
	{"SeIncreaseBasePriorityPrivilege", "Increase scheduling priority"},
	{"SeProfileSingleProcessPrivilege", "Profile single process"},
	{"SeSystemProfilePrivilege", "Profile system performance"},
	{"SeUndockPrivilege", "Remove computer from docking station"},
	{"SeManageVolumePrivilege", "Perform volume maintenance tasks"},
	{"SeEnableDelegationPrivilege", "Enable computer and user accounts to be trusted for delegation"},
	{"SeMachineAccountPrivilege", "Add workstations to domain"},
	{"SeTcbPrivilege", "Act as part of the operating system"},
	{"SeLockMemoryPrivilege", "Lock pages in memory"},
	{"SeRelabelPrivilege", "Modify an object label"},
	{"SeSyncAgentPrivilege", "Synchronize directory service data"},
	{"SeTrustedCredManAccessPrivilege", "Access Credential Manager as a trusted caller"},
	{"SeCreatePagefilePrivilege", "Create a pagefile"},
	{"SeCreateSymbolicLinkPrivilege", "Create symbolic links"},
	{"SeIncreaseWorkingSetPrivilege", "Increase a process working set"},
}

var (
	sidRe = regexp.MustCompile(`^S-1-\d{1,3}(-\d{1,10}){1,15}$`)
)

// WellKnown are principals the user rights editor offers by name.
var WellKnown = []struct{ SID, Name string }{
	{"S-1-1-0", "Everyone"}, {"S-1-5-11", "Authenticated Users"}, {"S-1-5-32-544", "Administrators"}, {"S-1-5-32-545", "Users"},
	{"S-1-5-32-546", "Guests"}, {"S-1-5-32-547", "Power Users"}, {"S-1-5-32-551", "Backup Operators"}, {"S-1-5-32-555", "Remote Desktop Users"},
	{"S-1-5-32-559", "Performance Log Users"}, {"S-1-5-18", "Local System"}, {"S-1-5-19", "Local Service"}, {"S-1-5-20", "Network Service"},
	{"S-1-5-6", "Service"}, {"S-1-5-4", "Interactive"}, {"S-1-5-2", "Network"}, {"S-1-5-9", "Enterprise Domain Controllers"},
}

// Catalog returns the typed settings: the account, lockout and Kerberos policy, each user right, and the curated security options.
func Catalog() []Setting {
	out := make([]Setting, 0, len(catalog)+len(Privileges)+12)
	out = append(out, catalog...)
	out = append(out, eventLogSettings()...)
	for _, p := range Privileges {
		out = append(out, Setting{ID: p.Name, Group: grpRights, Label: p.Label, Kind: "principals", Section: "Privilege Rights", Key: p.Name})
	}
	return out
}

// Lookup finds a typed setting by identifier.
func Lookup(id string) (Setting, bool) {
	for _, s := range Catalog() {
		if s.ID == id {
			return s, true
		}
	}
	return Setting{}, false
}

// Value of a setting in a file: a number for int, bool and enum, text, or the principals of a user right (each as "*SID" or a name).
func (f *INF) Value(s Setting) (any, bool) {
	raw, ok := f.Get(s.Section, s.Key)
	if !ok {
		return nil, false
	}
	switch s.Kind {
	case "principals":
		return splitPrincipals(raw), true
	case "text":
		if s.RegType == 1 {
			if _, v, found := strings.Cut(raw, ","); found {
				return v, true
			}
			return raw, true
		}
		return strings.Trim(raw, `"`), true
	}
	if s.RegType != 0 {
		if _, v, found := strings.Cut(raw, ","); found {
			raw = v
		}
	}
	v, err := strconv.Atoi(strings.TrimSpace(raw))
	if err != nil {
		return nil, false
	}
	return v, true
}

func splitPrincipals(raw string) []string {
	out := []string{}
	for _, p := range strings.Split(raw, ",") {
		if p = strings.TrimSpace(p); p != "" {
			out = append(out, p)
		}
	}
	return out
}

// Op is one typed change: set a setting to a value, or take it out of the file (Not Configured).
type Op struct {
	ID     string `json:"id"`
	Value  any    `json:"value,omitempty"`
	Remove bool   `json:"remove,omitempty"`
}

// MaxPrincipals bounds a user right's list.
const MaxPrincipals = 60

// CheckValue says why a value is not allowed for a setting, or "". For a user right it also returns the principals in the form the
// file stores (SIDs with a "*" in front).
func CheckValue(s Setting, v any) (string, []string) {
	switch s.Kind {
	case "int", "bool", "enum":
		num, ok := toInt(v)
		if !ok {
			return "Give a whole number.", nil
		}
		if num < s.Min || num > s.Max {
			return fmt.Sprintf("The value must be from %d to %d.", s.Min, s.Max), nil
		}
		if s.Step > 1 && num%s.Step != 0 {
			return fmt.Sprintf("The value must be a multiple of %d.", s.Step), nil
		}
		if s.Kind == "enum" {
			for _, o := range s.Options {
				if o.Value == num {
					return "", nil
				}
			}
			return "Pick one of the choices.", nil
		}
	case "text":
		str, ok := v.(string)
		if !ok {
			return "Give text.", nil
		}
		if s.Max > 0 && len([]rune(str)) > s.Max {
			return fmt.Sprintf("At most %d characters.", s.Max), nil
		}
		if len(str) > 2000 || strings.ContainsAny(str, "\r\n\x00") || (s.RegType == 0 && strings.Contains(str, `"`)) {
			return "That text is not allowed here (a line break, a quote or too long).", nil
		}
	case "principals":
		items, ok := toStrings(v)
		if !ok {
			return "Give a list of principals.", nil
		}
		if len(items) > MaxPrincipals {
			return "At most 60 principals.", nil
		}
		out := make([]string, 0, len(items))
		seen := map[string]bool{}
		for _, it := range items {
			it = strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(it), "*"))
			if !sidRe.MatchString(it) {
				return fmt.Sprintf("%q is not a security identifier (SID), such as S-1-5-32-544.", it), nil
			}
			if !seen[it] {
				seen[it] = true
				out = append(out, "*"+it)
			}
		}
		return "", out
	}
	return "", nil
}

func toInt(v any) (int, bool) {
	switch x := v.(type) {
	case float64:
		if x != float64(int(x)) {
			return 0, false
		}
		return int(x), true
	case int:
		return x, true
	case string:
		i, err := strconv.Atoi(strings.TrimSpace(x))
		return i, err == nil
	}
	return 0, false
}

func toStrings(v any) ([]string, bool) {
	switch x := v.(type) {
	case nil:
		return nil, true
	case []string:
		return x, true
	case []any:
		out := make([]string, 0, len(x))
		for _, e := range x {
			s, ok := e.(string)
			if !ok {
				return nil, false
			}
			out = append(out, s)
		}
		return out, true
	}
	return nil, false
}

// Apply makes the typed changes in the file. Every value is checked before anything is written, so a bad one changes nothing.
func Apply(f *INF, ops []Op) error {
	type step struct {
		s     Setting
		op    Op
		items []string
	}
	steps := make([]step, 0, len(ops))
	for _, op := range ops {
		s, ok := Lookup(op.ID)
		if !ok {
			return fmt.Errorf("%q is not a setting this editor changes", op.ID)
		}
		st := step{s: s, op: op}
		if !op.Remove {
			msg, items := CheckValue(s, op.Value)
			if msg != "" {
				return fmt.Errorf("%s: %s", s.Label, msg)
			}
			st.items = items
		}
		steps = append(steps, st)
	}
	for _, st := range steps {
		if st.op.Remove {
			f.Delete(st.s.Section, st.s.Key)
			continue
		}
		f.Set(st.s.Section, st.s.Key, st.s.format(st.op.Value, st.items))
	}
	return checkLogRetention(f)
}

// checkLogRetention refuses a log set to overwrite by age without a number of days: Windows would read that as no limit.
func checkLogRetention(f *INF) error {
	for _, l := range logSections {
		if v, ok := f.Get(l.Section, "AuditLogRetentionPeriod"); ok && strings.TrimSpace(v) == "1" {
			if _, has := f.Get(l.Section, "RetentionDays"); !has {
				return fmt.Errorf("%s: give the number of days to keep events, or pick another retention method", l.Label)
			}
		}
	}
	return nil
}

func (s Setting) format(v any, items []string) string {
	switch s.Kind {
	case "principals":
		return strings.Join(items, ",")
	case "text":
		str := v.(string)
		if s.RegType == 1 {
			return "1," + str
		}
		return `"` + str + `"`
	}
	num, _ := toInt(v)
	if s.RegType != 0 {
		return fmt.Sprintf("%d,%d", s.RegType, num)
	}
	return strconv.Itoa(num)
}

// RestrictedGroup is a group whose membership the policy forces.
type RestrictedGroup struct {
	Group    string   `json:"group"` // a SID, as "*S-1-..."
	Members  []string `json:"members"`
	MemberOf []string `json:"memberOf"`
	HasMem   bool     `json:"hasMembers"`
	HasOf    bool     `json:"hasMemberOf"`
}

const groupSection = "Group Membership"

// RestrictedGroups lists the groups the file restricts.
func (f *INF) RestrictedGroups() []RestrictedGroup {
	idx := map[string]*RestrictedGroup{}
	var order []string
	for _, l := range f.Lines(groupSection) {
		if !l.KV {
			continue
		}
		name, kind := "", ""
		switch {
		case strings.HasSuffix(strings.ToLower(l.Key), "__members"):
			name, kind = l.Key[:len(l.Key)-len("__members")], "m"
		case strings.HasSuffix(strings.ToLower(l.Key), "__memberof"):
			name, kind = l.Key[:len(l.Key)-len("__memberof")], "o"
		default:
			continue
		}
		g, ok := idx[strings.ToLower(name)]
		if !ok {
			g = &RestrictedGroup{Group: name, Members: []string{}, MemberOf: []string{}}
			idx[strings.ToLower(name)] = g
			order = append(order, strings.ToLower(name))
		}
		if kind == "m" {
			g.Members, g.HasMem = splitPrincipals(l.Value), true
		} else {
			g.MemberOf, g.HasOf = splitPrincipals(l.Value), true
		}
	}
	out := make([]RestrictedGroup, 0, len(order))
	for _, k := range order {
		out = append(out, *idx[k])
	}
	return out
}

func normSIDs(items []string) ([]string, error) {
	out := make([]string, 0, len(items))
	for _, it := range items {
		it = strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(it), "*"))
		if !sidRe.MatchString(it) {
			return nil, fmt.Errorf("%q is not a security identifier (SID)", it)
		}
		out = append(out, "*"+it)
	}
	if len(out) > MaxPrincipals {
		return nil, fmt.Errorf("at most %d principals", MaxPrincipals)
	}
	return out, nil
}

// SetRestrictedGroup forces a group's members (nil leaves that part out) and the groups it belongs to. The group is a SID.
func (f *INF) SetRestrictedGroup(group string, members, memberOf []string, hasMembers, hasMemberOf bool) error {
	g, err := normSIDs([]string{group})
	if err != nil {
		return err
	}
	m, err := normSIDs(members)
	if err != nil {
		return err
	}
	o, err := normSIDs(memberOf)
	if err != nil {
		return err
	}
	if !hasMembers && !hasMemberOf {
		return fmt.Errorf("a restricted group needs its members or the groups it belongs to")
	}
	f.Delete(groupSection, g[0]+"__Members")
	f.Delete(groupSection, g[0]+"__Memberof")
	if hasMembers {
		f.Set(groupSection, g[0]+"__Members", strings.Join(m, ","))
	}
	if hasMemberOf {
		f.Set(groupSection, g[0]+"__Memberof", strings.Join(o, ","))
	}
	return nil
}

// RemoveRestrictedGroup stops restricting a group.
func (f *INF) RemoveRestrictedGroup(group string) {
	g := "*" + strings.TrimPrefix(strings.TrimSpace(group), "*")
	f.Delete(groupSection, g+"__Members")
	f.Delete(groupSection, g+"__Memberof")
}

// ServiceSetting is a service's startup mode in the policy.
type ServiceSetting struct {
	Name    string `json:"name"`
	Startup int    `json:"startup"` // 2 automatic, 3 manual, 4 disabled
	SDDL    string `json:"sddl"`
}

const serviceSection = "Service General Setting"

// DefaultServiceSDDL is the permission a service has when it is first made part of a policy: the one Windows' own templates use.
const DefaultServiceSDDL = "D:AR(A;;CCLCSWRPWPDTLOCRRC;;;SY)(A;;CCDCLCSWRPWPDTLOCRSDRCWDWO;;;BA)(A;;CCLCSWLOCRRC;;;IU)(A;;CCLCSWLOCRRC;;;SU)"

var (
	svcNameRe = regexp.MustCompile(`^[A-Za-z0-9_.$ -]{1,80}$`)
	sddlRe    = regexp.MustCompile(`^(D:(P|AR|PAR|AI|PAI)?(\([A-Za-z0-9;_\-]*\))*)?(S:(P|AR|PAR|AI|PAI)?(\([A-Za-z0-9;_\-:]*\))*)?$`)
)

func parseServiceLine(raw string) (ServiceSetting, bool) {
	parts := strings.SplitN(strings.TrimSpace(raw), ",", 3)
	if len(parts) != 3 {
		return ServiceSetting{}, false
	}
	st, err := strconv.Atoi(strings.TrimSpace(parts[1]))
	if err != nil {
		return ServiceSetting{}, false
	}
	return ServiceSetting{Name: strings.Trim(strings.TrimSpace(parts[0]), `"`), Startup: st, SDDL: strings.Trim(strings.TrimSpace(parts[2]), `"`)}, true
}

// Services lists the services the policy sets.
func (f *INF) Services() []ServiceSetting {
	out := []ServiceSetting{}
	for _, l := range f.Lines(serviceSection) {
		if s, ok := parseServiceLine(l.Raw); ok {
			out = append(out, s)
		}
	}
	return out
}

// SetService sets a service's startup mode, keeping its permission when it has one.
func (f *INF) SetService(name string, startup int) error {
	if !svcNameRe.MatchString(name) {
		return fmt.Errorf("that is not a service name")
	}
	if startup < 2 || startup > 4 {
		return fmt.Errorf("startup is 2 (automatic), 3 (manual) or 4 (disabled)")
	}
	lines := f.Lines(serviceSection)
	sddl := DefaultServiceSDDL
	replaced := false
	out := make([]Line, 0, len(lines)+1)
	for _, l := range lines {
		if s, ok := parseServiceLine(l.Raw); ok && strings.EqualFold(s.Name, name) {
			sddl = s.SDDL
			out = append(out, RawLine(fmt.Sprintf(`"%s",%d,"%s"`, s.Name, startup, sddl)))
			replaced = true
			continue
		}
		out = append(out, l)
	}
	if !replaced {
		out = append(out, RawLine(fmt.Sprintf(`"%s",%d,"%s"`, name, startup, sddl)))
	}
	f.SetLines(serviceSection, out)
	return nil
}

// RemoveService takes a service out of the policy.
func (f *INF) RemoveService(name string) {
	var out []Line
	for _, l := range f.Lines(serviceSection) {
		if s, ok := parseServiceLine(l.Raw); ok && strings.EqualFold(s.Name, name) {
			continue
		}
		out = append(out, l)
	}
	f.SetLines(serviceSection, out)
}

// Permission is a registry key or file the policy sets permissions on.
type Permission struct {
	Kind string `json:"kind"` // registry or file
	Path string `json:"path"`
	Mode int    `json:"mode"` // 0 propagate to children, 1 replace on children, 2 do not allow permissions to be replaced
	SDDL string `json:"sddl"`
}

func permSection(kind string) string {
	if kind == "registry" {
		return "Registry Keys"
	}
	return "File Security"
}

func parsePermLine(raw string) (Permission, bool) {
	t := strings.TrimSpace(raw)
	if !strings.HasPrefix(t, `"`) {
		return Permission{}, false
	}
	end := strings.Index(t[1:], `"`)
	if end < 0 {
		return Permission{}, false
	}
	rest := strings.SplitN(strings.TrimPrefix(t[end+2:], ","), ",", 2)
	if len(rest) != 2 {
		return Permission{}, false
	}
	m, err := strconv.Atoi(strings.TrimSpace(rest[0]))
	if err != nil {
		return Permission{}, false
	}
	return Permission{Path: t[1 : end+1], Mode: m, SDDL: strings.Trim(strings.TrimSpace(rest[1]), `"`)}, true
}

// Permissions lists the registry and file permissions the policy sets.
func (f *INF) Permissions() []Permission {
	out := []Permission{}
	for _, kind := range []string{"registry", "file"} {
		for _, l := range f.Lines(permSection(kind)) {
			if p, ok := parsePermLine(l.Raw); ok {
				p.Kind = kind
				out = append(out, p)
			}
		}
	}
	return out
}

// SetPermission sets the permissions of a path.
func (f *INF) SetPermission(p Permission) error {
	if p.Kind != "registry" && p.Kind != "file" {
		return fmt.Errorf("a permission is on a registry key or a file")
	}
	if p.Path == "" || len(p.Path) > 500 || strings.ContainsAny(p.Path, "\"\r\n\x00") {
		return fmt.Errorf("that path is not allowed")
	}
	if p.Kind == "registry" && !strings.HasPrefix(strings.ToUpper(p.Path), `MACHINE\`) && !strings.HasPrefix(strings.ToUpper(p.Path), `USERS\`) {
		return fmt.Errorf(`a registry path starts with MACHINE\ or USERS\`)
	}
	if p.Mode < 0 || p.Mode > 2 {
		return fmt.Errorf("the mode is 0, 1 or 2")
	}
	if p.SDDL == "" || len(p.SDDL) > 2000 || !sddlRe.MatchString(p.SDDL) {
		return fmt.Errorf("that permission is not in SDDL form, such as D:AR(A;OICI;FA;;;BA)")
	}
	sec := permSection(p.Kind)
	out := []Line{}
	replaced := false
	line := RawLine(fmt.Sprintf(`"%s",%d,"%s"`, p.Path, p.Mode, p.SDDL))
	for _, l := range f.Lines(sec) {
		if q, ok := parsePermLine(l.Raw); ok && strings.EqualFold(q.Path, p.Path) {
			out = append(out, line)
			replaced = true
			continue
		}
		out = append(out, l)
	}
	if !replaced {
		out = append(out, line)
	}
	f.SetLines(sec, out)
	return nil
}

// RemovePermission takes a path out of the policy.
func (f *INF) RemovePermission(kind, path string) {
	sec := permSection(kind)
	var out []Line
	for _, l := range f.Lines(sec) {
		if q, ok := parsePermLine(l.Raw); ok && strings.EqualFold(q.Path, path) {
			continue
		}
		out = append(out, l)
	}
	f.SetLines(sec, out)
}

package jobs

import (
	"bytes"
	_ "embed" // the Windows script and its settings
	"encoding/json"
	"fmt"
	"net/netip"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/paulmataruso/easyrmm/internal/winpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// Hardening Windows computers and servers (ADR-0054): the same job kind,
// API and tables as Linux (ADR-0051), with Windows' own script, modules,
// options and result fields. This release checks only.

// Platforms a hardening job is for. A job names the modules of one.
const (
	HardeningLinux   = "linux"
	HardeningWindows = "windows"
)

// WindowsHardeningModules are Windows' modules, in the order the script
// runs them and the console lists them. Audit, device-guard, bitlocker, laps
// and the last four only report (ErReportOnly in the script).
var WindowsHardeningModules = []string{
	"accounts", "firewall", "defender", "asr", "smb", "smb-signing", "ntlm", "wdigest", "lsa-protection",
	"name-resolution", "powershell", "rdp", "uac", "autoplay", "anonymous", "winrm", "printing", "features", "tls",
	"audit", "device-guard", "bitlocker", "laps",
	// ADR-0078, C3.
	"session", "removable", "mobile-code", "rights", "time", "app-control", "office",
	// ADR-0078, C4: the domain controller's own checks; they only read.
	"dc",
}

// WindowsHardeningOptions are Windows' options besides the ports
// (HardeningOptions' AllowTCP and AllowUDP, for the firewall). Each applies
// to one module, except DomainController, which applies to the job.
type WindowsHardeningOptions struct {
	PortsChecked           bool     `json:"portsChecked,omitempty"`
	FirewallServer         bool     `json:"firewallServer,omitempty"`
	DomainController       bool     `json:"domainController,omitempty"`
	DefenderServerRealtime bool     `json:"defenderServerRealtime,omitempty"`
	SmartScreenBlock       bool     `json:"smartScreenBlock,omitempty"`
	CloudBlockHigh         bool     `json:"cloudBlockHigh,omitempty"`
	ASRBlock               []string `json:"asrBlock,omitempty"`
	LSAUEFILock            bool     `json:"lsaUefiLock,omitempty"`
	LSAUnaudited           bool     `json:"lsaUnaudited,omitempty"`
	LockoutExposed         bool     `json:"lockoutExposed,omitempty"`
	UACEnable              bool     `json:"uacEnable,omitempty"`
	UACBuiltinAdmin        bool     `json:"uacBuiltinAdmin,omitempty"`
	DenyUserElevation      bool     `json:"denyUserElevation,omitempty"`
	WinRMBasicOff          bool     `json:"winrmBasicOff,omitempty"`
	SpoolerOff             bool     `json:"spoolerOff,omitempty"`
	// DenyLogonRisk and LastAdminRisk lift the guards of the sign-in rights and of disabling the built-in Administrator (ADR-0073).
	DenyLogonRisk bool `json:"denyLogonRisk,omitempty"`
	// RenameAdmin and RenameGuest are the new names of the built-in Administrator and Guest accounts: renaming is always allowed, and
	// the name is in the audit row with the rest of the options.
	RenameAdmin   string `json:"renameAdmin,omitempty"`
	RenameGuest   string `json:"renameGuest,omitempty"`
	LastAdminRisk bool   `json:"lastAdminRisk,omitempty"`
}

// accountName is a new name for a built-in account.
var accountName = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9 _.-]{0,19}$`)

// windowsSwitch is an option without a value: its argument, its module
// ("" for the whole job), and where the job's options hold it.
type windowsSwitch struct {
	arg, module, field string
	on                 func(*HardeningOptions) bool
}

var windowsSwitches = []windowsSwitch{
	{"ports-checked", "firewall", "portsChecked", func(o *HardeningOptions) bool { return o.PortsChecked }},
	{"firewall-server", "firewall", "firewallServer", func(o *HardeningOptions) bool { return o.FirewallServer }},
	{"domain-controller", "", "domainController", func(o *HardeningOptions) bool { return o.DomainController }},
	{"defender-server-realtime", "defender", "defenderServerRealtime", func(o *HardeningOptions) bool { return o.DefenderServerRealtime }},
	{"smartscreen-block", "defender", "smartScreenBlock", func(o *HardeningOptions) bool { return o.SmartScreenBlock }},
	{"cloud-block-high", "defender", "cloudBlockHigh", func(o *HardeningOptions) bool { return o.CloudBlockHigh }},
	{"lsa-uefi-lock", "lsa-protection", "lsaUefiLock", func(o *HardeningOptions) bool { return o.LSAUEFILock }},
	{"lsa-unaudited", "lsa-protection", "lsaUnaudited", func(o *HardeningOptions) bool { return o.LSAUnaudited }},
	{"lockout-exposed", "accounts", "lockoutExposed", func(o *HardeningOptions) bool { return o.LockoutExposed }},
	{"uac-enable", "uac", "uacEnable", func(o *HardeningOptions) bool { return o.UACEnable }},
	{"uac-builtin-admin", "uac", "uacBuiltinAdmin", func(o *HardeningOptions) bool { return o.UACBuiltinAdmin }},
	{"deny-user-elevation", "uac", "denyUserElevation", func(o *HardeningOptions) bool { return o.DenyUserElevation }},
	{"winrm-basic-off", "winrm", "winrmBasicOff", func(o *HardeningOptions) bool { return o.WinRMBasicOff }},
	{"spooler-off", "printing", "spoolerOff", func(o *HardeningOptions) bool { return o.SpoolerOff }},
	{"deny-logon-risk", "accounts", "denyLogonRisk", func(o *HardeningOptions) bool { return o.DenyLogonRisk }},
	{"last-admin-risk", "accounts", "lastAdminRisk", func(o *HardeningOptions) bool { return o.LastAdminRisk }},
}

// platform is the job's platform; jobs made before Windows have none and
// are Linux's.
func (h Hardening) platform() string {
	if h.Platform == "" {
		return HardeningLinux
	}
	return h.Platform
}

// modules are the platform's modules.
func (h Hardening) modules() []string {
	if h.platform() == HardeningWindows {
		return WindowsHardeningModules
	}
	return HardeningModules
}

// validate checks a request for either platform. A Linux job keeps no
// platform, so that its stored form is as before Windows.
func (h *Hardening) validate(f apperr.Fields) {
	switch h.Platform {
	case "", HardeningLinux:
		h.Platform = ""
		f.Check(len(h.Settings) == 0, "settings", "Setting IDs are for Windows.")
		h.check(f)
		f.Check(!h.Options.anyWindows(), "options", "These options are for Windows.")
	case HardeningWindows:
		h.checkWindows(f)
	default:
		f.Add("platform", "Choose linux or windows.")
	}
}

// anyWindows reports whether any of Windows' options is set.
func (o WindowsHardeningOptions) anyWindows() bool {
	return o.ASRBlock != nil || o.PortsChecked || o.FirewallServer || o.DomainController ||
		o.DefenderServerRealtime || o.SmartScreenBlock || o.CloudBlockHigh || o.LSAUEFILock || o.LSAUnaudited ||
		o.LockoutExposed || o.UACEnable || o.UACBuiltinAdmin || o.DenyUserElevation || o.WinRMBasicOff || o.SpoolerOff ||
		o.DenyLogonRisk || o.LastAdminRisk || o.RenameAdmin != "" || o.RenameGuest != ""
}

// checkWindows validates a Windows request and puts its modules and
// options in their canonical form.
func (h *Hardening) checkWindows(f apperr.Fields) {
	_, known := hardeningModes[h.Mode]
	f.Check(known, "mode", "Choose check, apply or undo.")
	if len(h.Settings) > 0 {
		if len(h.Modules) > 0 {
			f.Add("settings", "Name modules or settings, not both.")
			return
		}
		ids, modules, bad := windowsSettingModules(h.Settings)
		if bad != "" {
			f.Add("settings", fmt.Sprintf("There is no Windows hardening setting %q.", truncateRunes(bad, 40)))
			return
		}
		h.Settings, h.Modules = ids, modules
	} else {
		h.Settings = nil
	}
	chosen := map[string]bool{}
	for _, m := range h.Modules {
		if !slices.Contains(WindowsHardeningModules, m) {
			f.Add("modules", fmt.Sprintf("There is no Windows hardening module %q.", truncateRunes(m, 40)))
			return
		}
		chosen[m] = true
	}
	if len(chosen) == 0 {
		f.Add("modules", "Choose at least one module.")
		return
	}
	h.Modules = slices.DeleteFunc(slices.Clone(WindowsHardeningModules), func(m string) bool { return !chosen[m] })
	o := &h.Options
	f.Check(len(o.Trusted) == 0 && !o.RootPasswordOff && !o.PasswordOff && !o.EPEL, "options", "These options are for Linux.")
	var bad bool
	if o.AllowTCP, bad = ports(o.AllowTCP); bad {
		f.Add("options.allowTcp", "Enter ports from 1 to 65535, or ranges such as 9000-9100, at most 64.")
	}
	if o.AllowUDP, bad = ports(o.AllowUDP); bad {
		f.Add("options.allowUdp", "Enter ports from 1 to 65535, or ranges such as 9000-9100, at most 64.")
	}
	if o.ASRBlock, bad = asrRules(o.ASRBlock); bad {
		f.Add("options.asrBlock", "Choose attack surface reduction rules from the list that may be blocked.")
	}
	needs := func(set bool, field, module string) {
		f.Check(!set || chosen[module], field, "This option applies to "+module+"; choose that module too.")
	}
	// Undo reverses what the record says, whatever the options were; only
	// the domain controller's choice, which apply and undo both need.
	if h.Mode == HardeningUndo {
		rest := *o
		rest.DomainController = false
		f.Check(len(rest.AllowTCP) == 0 && len(rest.AllowUDP) == 0 && !rest.anyWindows(), "options", "Undo takes no options but domainController.")
	}
	needs(len(o.AllowTCP) > 0, "options.allowTcp", "firewall")
	needs(len(o.AllowUDP) > 0, "options.allowUdp", "firewall")
	needs(len(o.ASRBlock) > 0, "options.asrBlock", "asr")
	for _, r := range []struct{ name, field, old string }{{o.RenameAdmin, "options.renameAdmin", "Administrator"}, {o.RenameGuest, "options.renameGuest", "Guest"}} {
		if r.name != "" {
			f.Check(accountName.MatchString(r.name) && r.name != r.old, r.field, "Give a new name of 1 to 20 letters, digits, spaces, dots, dashes or underscores, other than "+r.old+".")
			needs(true, r.field, "accounts")
		}
	}
	for _, s := range windowsSwitches {
		if s.module != "" {
			needs(s.on(o), "options."+s.field, s.module)
		}
	}
}

// ASRBlockable are the attack surface reduction rules that the asr module
// audits and asr-block may block instead: every rule it audits, except
// process creations from PSExec and WMI, which it never blocks (ADR-0054).
var ASRBlockable = []string{
	"01443614-cd74-433a-b99e-2ecdc07bfc25", "c1db55ab-c21a-4637-bb3f-a12568109d35",
	"7674ba52-37eb-4a4f-a9a1-f0f9a1619a2c", "d4f940ab-401b-4efc-aadc-ad5f3c50688a",
	"be9ba2d9-53ea-4cdc-84e5-9b1eeee46550", "5beb7efe-fd9a-4556-801d-275e5ffc04cc",
	"d3e037e1-3eb8-44c8-a917-57927947596d", "3b576869-a4ec-4529-8536-b80a7769e899",
	"75668c1f-73b5-4cf0-bb93-3ecf5cb7cc84", "26190899-1602-49e8-8b27-eb1d0a1ce869",
	"b2b3f03d-6a65-4f7b-a9c7-1c7ef74a9ba4", "92e97fa1-2edf-4476-bdd6-9dd0b4dddc7b",
}

// asrRules checks and normalizes asr-block's rules: lower case, each once,
// in ASRBlockable's order.
func asrRules(in []string) (out []string, bad bool) {
	if len(in) > len(ASRBlockable) {
		return nil, true
	}
	chosen := map[string]bool{}
	for _, r := range in {
		r = strings.ToLower(strings.TrimSpace(r))
		if !slices.Contains(ASRBlockable, r) {
			return nil, true
		}
		chosen[r] = true
	}
	for _, r := range ASRBlockable {
		if chosen[r] {
			out = append(out, r)
		}
	}
	return out, false
}

// windowsSettingModules checks setting IDs and gives them in the settings
// file's order, with the modules they belong to in the script's order; bad
// is the first ID that is not a setting.
func windowsSettingModules(in []string) (ids, modules []string, bad string) {
	if len(in) > len(windowsSettings) {
		return nil, nil, in[0]
	}
	chosen := map[string]bool{}
	for _, id := range in {
		if !slices.ContainsFunc(windowsSettings, func(s windowsSetting) bool { return s.ID == id }) {
			return nil, nil, id
		}
		chosen[id] = true
	}
	mods := map[string]bool{}
	for _, s := range windowsSettings {
		if chosen[s.ID] {
			ids = append(ids, s.ID)
			mods[s.Module] = true
		}
	}
	modules = slices.DeleteFunc(slices.Clone(WindowsHardeningModules), func(m string) bool { return !mods[m] })
	return ids, modules, ""
}

// windowsArgs are the Windows script's arguments: the mode, the modules or
// --settings and the IDs, the lists, each switch, and for apply the guard.
func (h Hardening) windowsArgs() []string {
	if h.Mode == HardeningConfirm {
		return []string{HardeningConfirm}
	}
	a := []string{h.Mode, strings.Join(h.Modules, ",")}
	if h.Settings != nil {
		a = []string{h.Mode, "--settings", strings.Join(h.Settings, ",")}
	}
	for _, l := range []struct {
		name string
		v    []string
	}{{"allow-tcp", h.Options.AllowTCP}, {"allow-udp", h.Options.AllowUDP}, {"asr-block", h.Options.ASRBlock}} {
		if len(l.v) > 0 {
			a = append(a, l.name+"="+strings.Join(l.v, ","))
		}
	}
	for _, s := range windowsSwitches {
		if s.on(&h.Options) {
			a = append(a, s.arg)
		}
	}
	for _, r := range []struct{ arg, v string }{{"rename-admin", h.Options.RenameAdmin}, {"rename-guest", h.Options.RenameGuest}} {
		if r.v != "" {
			a = append(a, r.arg+"="+r.v)
		}
	}
	if h.Mode == HardeningApply {
		a = append(a, "guard-minutes="+strconv.Itoa(GuardMinutes))
	}
	return a
}

// windowsLabel names a Windows job for job lists.
func (h Hardening) windowsLabel() string {
	l := map[string]string{HardeningCheck: "Check", HardeningApply: "Apply", HardeningUndo: "Undo", HardeningConfirm: "Confirm"}[h.Mode] + " Windows hardening"
	switch {
	case h.Mode == HardeningConfirm:
		return l + " change"
	case h.Settings != nil:
		return l + ": " + strconv.Itoa(len(h.Settings)) + pick(len(h.Settings), " setting", " settings") + " of " + moduleList(h.Modules)
	case len(h.Modules) == len(WindowsHardeningModules):
		return l + " (every module)"
	}
	return l + ": " + moduleList(h.Modules)
}

//go:embed hardening/windows.ps1
var windowsHardeningSource string

//go:embed hardening/windows-settings.json
var windowsSettingsJSON []byte

// windowsIncludeLine is where the server puts the ownership reader, the
// settings and the audit table into the script.
const windowsIncludeLine = "#EASYRMM-INCLUDE"

// windowsHardeningScript is the script a Windows job runs: windows.ps1
// with internal/winpolicy's reader, the settings and ADR-0060's audit table
// in place of its include line, as here-strings it reads as JSON.
var windowsHardeningScript = buildWindowsScript(windowsHardeningSource, winpolicy.Reader())

// buildWindowsScript puts the include in place. A checkout has the .ps1
// files with CRLF line ends (.gitattributes) and a build from an archive
// may have LF: the script keeps whichever its source has, everywhere.
func buildWindowsScript(source, reader string) string {
	nl := "\n"
	if strings.Contains(source, "\r\n") {
		nl = "\r\n"
	}
	lf := func(s string) string { return strings.ReplaceAll(strings.ReplaceAll(s, "\r\n", "\n"), "\n", nl) }
	var settings bytes.Buffer
	if err := json.Compact(&settings, windowsSettingsJSON); err != nil {
		panic("jobs: windows-settings.json: " + err.Error())
	}
	include := lf(reader) + nl +
		"$ErSettingsJson = @'" + nl + settings.String() + nl + "'@" + nl +
		"$ErAuditTableJson = @'" + nl + winpolicy.AuditJSON() + nl + "'@" + nl
	line := windowsIncludeLine + nl
	if strings.Count(source, line) != 1 {
		panic("jobs: windows.ps1 must have one include line")
	}
	return strings.Replace(source, line, include, 1)
}

// windowsSetting is a row of windows-settings.json: one setting the
// script checks. The fields after Kind say how it reads the value and
// what it wants; the server uses the ID, module and citation.
type windowsSetting struct {
	ID     string `json:"id"`
	Module string `json:"module"`
	What   string `json:"what"`
	// Kind is how the script reads it: registry, secedit, smb, feature,
	// firewall, defender, smartscreen, asr, winrm, schannel, or custom (by
	// ID).
	Kind       string            `json:"kind"`
	Key        string            `json:"key,omitempty"`
	Path       string            `json:"path,omitempty"`
	Name       string            `json:"name,omitempty"`
	Profile    string            `json:"profile,omitempty"`
	Side       string            `json:"side,omitempty"`
	Property   string            `json:"property,omitempty"`
	Feature    map[string]string `json:"feature,omitempty"`
	Rule       string            `json:"rule,omitempty"`
	LocalPath  string            `json:"localPath,omitempty"`
	LocalName  string            `json:"localName,omitempty"`
	Default    *int              `json:"default,omitempty"`
	Want       string            `json:"want,omitempty"`
	Data       json.RawMessage   `json:"data,omitempty"`
	Max        *int              `json:"max,omitempty"`
	OrEq       *int              `json:"orEq,omitempty"`
	Absent     string            `json:"absent,omitempty"`
	Block      bool              `json:"block,omitempty"`
	Option     string            `json:"option,omitempty"`
	OptionData json.RawMessage   `json:"optionData,omitempty"`
	Tamper     bool              `json:"tamper,omitempty"`
	Only       *struct {
		Client   *bool    `json:"client,omitempty"`
		NotRoles []string `json:"notRoles,omitempty"`
		// Roles are the only roles it applies to (ADR-0078, C4).
		Roles    []string `json:"roles,omitempty"`
		MinBuild int      `json:"minBuild,omitempty"`
	} `json:"only,omitempty"`
	// CSP is the Policy CSP's Area/Policy that sets the same value, read
	// while the computer is enrolled in an MDM.
	CSP string `json:"csp,omitempty"`
	// Cite is how the setting stands against its rules: meets (or empty),
	// differs (on purpose) or not_set (reported only, unless its option is
	// given).
	Cite string `json:"cite,omitempty"`
}

var windowsSettings = mustWindowsSettings(windowsSettingsJSON)

func mustWindowsSettings(b []byte) []windowsSetting {
	s, err := parseWindowsSettings(b)
	if err != nil {
		panic("jobs: windows-settings.json: " + err.Error())
	}
	return s
}

// The kinds of setting the script knows.
var windowsSettingKinds = []string{
	"registry", "secedit", "smb", "feature", "firewall", "defender", "smartscreen", "asr", "winrm", "schannel", "custom",
}

var settingID = regexp.MustCompile(`^[a-z][a-z0-9-]{0,63}$`)

// settingCSP is a Policy CSP policy as the reader takes it: Area/Policy.
var settingCSP = regexp.MustCompile(`^[A-Za-z0-9_]{1,64}/[A-Za-z0-9_]{1,128}$`)

// parseWindowsSettings reads the settings and checks what the server and
// the script rely on: known modules, kinds and citations, each ID once and
// prefixed with its module, options that exist and belong to the module,
// and a Policy CSP policy only where the Policy CSP has one: the firewall's
// settings are the Firewall CSP's, and the reader names the policies of
// security settings itself.
func parseWindowsSettings(b []byte) ([]windowsSetting, error) {
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	var file struct {
		Version  int              `json:"version"`
		Settings []windowsSetting `json:"settings"`
	}
	if err := dec.Decode(&file); err != nil {
		return nil, err
	}
	if file.Version != 1 || len(file.Settings) == 0 {
		return nil, fmt.Errorf("version 1 with settings expected")
	}
	seen := map[string]bool{}
	for _, s := range file.Settings {
		opt := -1
		for i, w := range windowsSwitches {
			if w.arg == s.Option {
				opt = i
			}
		}
		switch {
		case !settingID.MatchString(s.ID) || seen[s.ID]:
			return nil, fmt.Errorf("%q: not an ID, or listed twice", s.ID)
		case !slices.Contains(WindowsHardeningModules, s.Module) || !strings.HasPrefix(s.ID, s.Module+"-"):
			return nil, fmt.Errorf("%s: unknown module %q, or the ID does not start with it", s.ID, s.Module)
		case !slices.Contains(windowsSettingKinds, s.Kind):
			return nil, fmt.Errorf("%s: unknown kind %q", s.ID, s.Kind)
		case !slices.Contains([]string{"", "meets", "differs", "not_set"}, s.Cite):
			return nil, fmt.Errorf("%s: unknown citation %q", s.ID, s.Cite)
		case s.What == "" || !shortText(s.What, 120):
			return nil, fmt.Errorf("%s: no description", s.ID)
		case s.Option != "" && (opt < 0 || windowsSwitches[opt].module != s.Module):
			return nil, fmt.Errorf("%s: option %q is not one of its module's", s.ID, s.Option)
		case s.Kind == "asr" && !slices.Contains(ASRBlockable, s.Rule) && !s.Block && s.Rule != asrPSExec:
			return nil, fmt.Errorf("%s: rule %q is neither blocked nor blockable", s.ID, s.Rule)
		case s.CSP != "" && (!settingCSP.MatchString(s.CSP) || s.Kind == "firewall" || s.Kind == "secedit"):
			return nil, fmt.Errorf("%s: %q is not a Policy CSP policy for it", s.ID, s.CSP)
		}
		seen[s.ID] = true
	}
	return file.Settings, nil
}

// asrPSExec is the rule the module audits and never blocks.
const asrPSExec = "d1e49aac-8f56-4280-b9ba-993a6d77406c"

// HardeningWindowsPlatform is what a Windows result adds to the platform.
type HardeningWindowsPlatform struct {
	Build            int    `json:"build"`
	UBR              int    `json:"ubr"`
	DisplayVersion   string `json:"displayVersion"`
	Edition          string `json:"edition"`
	InstallationType string `json:"installationType"`
	// Role is workstation, member_server, standalone_server,
	// domain_controller, or unknown where Windows did not report it (the
	// computer is then check only, with the reason unreadable).
	Role string `json:"role"`
	// Joined is none, domain, entra, domain_entra, or unknown where either
	// join could not be read.
	Joined string `json:"joined"`
	// MDM is whether the computer is enrolled in an MDM; null where the
	// enrolments could not be read.
	MDM          *bool  `json:"mdm"`
	Architecture string `json:"architecture"`
	// LanguageMode is PowerShell's; anything but FullLanguage stops the
	// script, and the result then has no more than the fields above.
	LanguageMode string `json:"languageMode"`
	// Owners are the owners the ownership reader found on the computer.
	Owners *HardeningOwners `json:"owners,omitempty"`
	// CheckOnlyReasons are the reasons apply would be check only here
	// (winpolicy's Reasons).
	CheckOnlyReasons []string `json:"checkOnlyReasons,omitempty"`
	Notes            []string `json:"notes,omitempty"`
	// Hardening is the Hardening folder as the script found it.
	Hardening *HardeningFolder `json:"hardening,omitempty"`
}

// HardeningOwners are the owners found on a Windows computer.
type HardeningOwners struct {
	// GroupPolicyRecord is read, off (turned off by policy) or unread.
	GroupPolicyRecord         string `json:"groupPolicyRecord"`
	GroupPolicyPreferences    bool   `json:"groupPolicyPreferences"`
	MDM                       bool   `json:"mdm"`
	MDMWinsOverGP             bool   `json:"mdmWinsOverGp"`
	DefenderForEndpoint       bool   `json:"defenderForEndpoint"`
	ConfigMgr                 bool   `json:"configMgr"`
	DSC                       bool   `json:"dsc"`
	AzureMachineConfiguration bool   `json:"azureMachineConfiguration"`
	// OSConfig are OSConfig's active scenarios, where its module is
	// installed.
	OSConfig        []string `json:"osConfig"`
	TamperProtected bool     `json:"tamperProtected"`
}

// HardeningFolder is %ProgramData%\EasyRMM\Hardening as a run found it.
type HardeningFolder struct {
	// Folder is absent, present or refused.
	Folder string `json:"folder"`
	// CopySha256 is the hash of the script's copy, where there is one.
	CopySha256 string   `json:"copySha256"`
	Warnings   []string `json:"warnings"`
	// SetAside are the paths files that failed the check were moved to.
	SetAside []string `json:"setAside"`
}

// WindowsFinding is what a Windows module's check adds to its finding.
type WindowsFinding struct {
	Settings []HardeningSetting `json:"settings,omitempty"`
	// Managed are the settings another owner holds, with the owner and its
	// value (ADR-0054, Managed elsewhere).
	Managed []HardeningManaged `json:"managed,omitempty"`
	Notes   []string           `json:"notes,omitempty"`
	// SettingsOmitted is in_place or all when the result had to leave
	// settings out to stay within its limit.
	SettingsOmitted string `json:"settingsOmitted,omitempty"`
	// Restart: a change this apply made waits for a restart.
	Restart  bool               `json:"restart,omitempty"`
	Exposure *HardeningExposure `json:"exposure,omitempty"`
	// Harvest is what the harvest has collected for the module's guard
	// (ADR-0054, Evidence over weeks): the firewall's and LSA protection's.
	Harvest *WindowsHarvest `json:"harvest,omitempty"`
}

// WindowsHarvest is how far a module's harvest has come: the days it has
// covered without a gap against the days its guard needs, the gaps, and the
// values found (the ports that received allowed connections, or the
// plug-ins that protection would stop).
type WindowsHarvest struct {
	// Key is lsa or fw:<profile>.
	Key string `json:"key"`
	// State is collecting, ready, waiting_restart, ended or limit.
	State    string   `json:"state"`
	NeedDays float64  `json:"needDays"`
	Days     float64  `json:"days"`
	Since    string   `json:"since,omitempty"`
	Gaps     []string `json:"gaps,omitempty"`
	Values   int      `json:"values"`
	Found    []string `json:"found,omitempty"`
}

// valid checks a harvest's state and text.
func (h WindowsHarvest) valid() bool {
	if _, err := time.Parse(time.RFC3339, h.Since); h.Since != "" && err != nil {
		return false
	}
	return slices.Contains([]string{"collecting", "ready", "waiting_restart", "ended", "limit"}, h.State) &&
		(h.Key == "lsa" || strings.HasPrefix(h.Key, "fw:")) && shortText(h.Key, 32) &&
		h.NeedDays > 0 && h.Days >= 0 && h.Values >= 0 && h.Values <= 4096 &&
		len(h.Gaps) <= 3 && len(h.Found) <= 5 && textsShort(h.Gaps) && textsShort(h.Found)
}

// textsShort: every text is within the limit for a finding's text.
func textsShort(l []string) bool {
	return !slices.ContainsFunc(l, func(s string) bool { return !shortText(s, maxFindingText) })
}

// HardeningSetting is one setting as the check found it.
type HardeningSetting struct {
	ID string `json:"id"`
	// Item is the subcategory, log or rule a setting of several covers.
	Item string `json:"item,omitempty"`
	// State is in_place, not_in_place (apply would change it),
	// managed_elsewhere, check_only (an owner the reader cannot read may
	// hold it), not_applicable, reported (never changed), or unknown.
	State   string        `json:"state"`
	Value   string        `json:"value,omitempty"`
	Want    string        `json:"want,omitempty"`
	Note    string        `json:"note,omitempty"`
	Reasons []string      `json:"reasons,omitempty"`
	MDM     *HardeningMDM `json:"mdm,omitempty"`
	// Outcome is what an apply or undo did to the setting (applied,
	// unchanged, skipped, failed, restored or left), Before the value it
	// found, and ChangedAt when it changed it (ADR-0054: each change with
	// its time, which log collection and the fix queue read). State is
	// read again after the change.
	Outcome   string `json:"outcome,omitempty"`
	Before    string `json:"before,omitempty"`
	ChangedAt string `json:"changedAt,omitempty"`
}

// HardeningMDM is what the MDM reader found for a setting's CSP policy.
type HardeningMDM struct {
	CSP      string `json:"csp"`
	Config   string `json:"config"`
	Current  string `json:"current"`
	Provider string `json:"provider"`
}

// HardeningManaged is a setting another owner holds.
type HardeningManaged struct {
	// ID is the setting's, or the module's for another antivirus or
	// firewall.
	ID     string `json:"id"`
	Item   string `json:"item,omitempty"`
	Owner  string `json:"owner"`
	Policy string `json:"policy"`
	Value  string `json:"value"`
	// State is in_place (the owner's value is as strict as EasyRMM's) or
	// managed_elsewhere.
	State string `json:"state"`
}

// HardeningExposure is what the accounts module found in the Security
// log's failed sign-ins (ADR-0054, Accounts).
type HardeningExposure struct {
	// Exposed: failed sign-ins from public addresses, or an account with
	// 10 or more within 15 minutes.
	Exposed bool `json:"exposed"`
	// Accounts and Addresses are the failed sign-ins from public addresses.
	Accounts  []string `json:"accounts"`
	Addresses []string `json:"addresses"`
	// Bursts are the accounts with 10 or more failed sign-ins within 15
	// minutes, which the lockout would have locked.
	Bursts []string `json:"bursts"`
	// Since is how far back the log was read: 7 days, the log's oldest
	// event, or the oldest event read where the scan stopped at its limit.
	// It is null, with SinceReason, where that event is dated after the
	// check: written while the computer's clock was wrong, its time says
	// nothing of how far back the log goes.
	Since       *string `json:"since"`
	SinceReason string  `json:"sinceReason,omitempty"`
}

var settingStates = []string{
	"in_place", "not_in_place", "managed_elsewhere", "check_only", "not_applicable", "reported", "unknown",
}

const (
	maxSettings      = 100
	maxSettingText   = 120
	maxExposureItems = 10
)

var sha256Hex = regexp.MustCompile(`^[0-9a-f]{64}$`)

// validWindowsPlatform checks the Windows platform of a result.
func validWindowsPlatform(p HardeningPlatform) bool {
	w := p.Windows
	if w == nil || p.ID != "windows" || p.Container != "none" || !shortText(p.VersionID, 64) {
		return false
	}
	ok := w.Build >= 0 && w.UBR >= 0 && shortText(w.DisplayVersion, 32) && shortText(w.Edition, 64) &&
		shortText(w.InstallationType, 32) && shortText(w.Architecture, 16) &&
		slices.Contains([]string{"workstation", "member_server", "standalone_server", "domain_controller", "unknown"}, w.Role) &&
		slices.Contains([]string{"none", "domain", "entra", "domain_entra", "unknown"}, w.Joined) &&
		slices.Contains([]string{"FullLanguage", "ConstrainedLanguage", "RestrictedLanguage", "NoLanguage"}, w.LanguageMode) &&
		fewItems(w.Notes) && len(w.CheckOnlyReasons) <= len(winpolicy.Reasons)
	for _, r := range w.CheckOnlyReasons {
		ok = ok && slices.Contains(winpolicy.Reasons, r)
	}
	if o := w.Owners; o != nil {
		ok = ok && slices.Contains([]string{"read", "off", "unread"}, o.GroupPolicyRecord) && fewItems(o.OSConfig)
	}
	if f := w.Hardening; f != nil {
		ok = ok && slices.Contains([]string{"absent", "present", "refused"}, f.Folder) &&
			(f.CopySha256 == "" || sha256Hex.MatchString(f.CopySha256)) && fewItems(f.Warnings, f.SetAside)
	}
	return ok
}

// fewItems: no list longer than maxFindingItems.
func fewItems(lists ...[]string) bool {
	for _, l := range lists {
		if len(l) > maxFindingItems {
			return false
		}
	}
	return true
}

// tidyText is text the script read from the computer as a result keeps
// it: without control or format characters (bidirectional marks, zero
// width spaces) or line and paragraph separators (U+2028, U+2029), as the
// script's Limit-ErText leaves it, trimmed, at most n characters. Anyone
// who reaches the computer can put text there (the user name of a failed
// sign-in comes from the internet), so such text is tidied, never a reason
// to refuse the whole result.
func tidyText(s string, n int) string {
	s = cleanText(strings.Map(func(r rune) rune {
		if unicode.In(r, unicode.Cf, unicode.Zl, unicode.Zp) {
			return -1
		}
		return r
	}, s), false)
	if utf8.RuneCountInString(s) > n {
		s = strings.TrimSpace(string([]rune(s)[:n]))
	}
	return s
}

// tidyTexts tidies each text of a list and leaves out those that are then
// empty.
func tidyTexts(l []string, n int) []string {
	if l == nil {
		return nil
	}
	out := make([]string, 0, len(l))
	for _, t := range l {
		if t = tidyText(t, n); t != "" {
			out = append(out, t)
		}
	}
	return out
}

// tidyWindows tidies the text of a Windows result that the script read
// from the computer (tidyText), and leaves out addresses that are not
// addresses; codes, states, IDs and times are checked as they are.
func (r *hardeningResult) tidyWindows() {
	if w := r.Platform.Windows; w != nil {
		w.Notes = tidyTexts(w.Notes, maxFindingText)
		if o := w.Owners; o != nil {
			o.OSConfig = tidyTexts(o.OSConfig, 128)
		}
		if f := w.Hardening; f != nil {
			f.Warnings = tidyTexts(f.Warnings, maxFindingText)
			f.SetAside = tidyTexts(f.SetAside, maxFindingText)
		}
	}
	for i := range r.Modules {
		m := &r.Modules[i]
		m.Reason = tidyText(m.Reason, maxFindingText)
		m.Notes = tidyTexts(m.Notes, maxFindingText)
		for j := range m.Settings {
			st := &m.Settings[j]
			st.Value = tidyText(st.Value, maxSettingText)
			st.Before = tidyText(st.Before, maxSettingText)
			st.Note = tidyText(st.Note, maxFindingText)
			if d := st.MDM; d != nil {
				d.Config, d.Current, d.Provider = tidyText(d.Config, 80), tidyText(d.Current, 80), tidyText(d.Provider, 80)
			}
		}
		for j := range m.Managed {
			m.Managed[j].Policy = tidyText(m.Managed[j].Policy, maxSettingText)
			m.Managed[j].Value = tidyText(m.Managed[j].Value, maxSettingText)
		}
		if e := m.Exposure; e != nil {
			e.Accounts = tidyTexts(e.Accounts, 64)
			e.Bursts = tidyTexts(e.Bursts, 64)
			e.SinceReason = tidyText(e.SinceReason, maxFindingText)
			e.Addresses = slices.DeleteFunc(e.Addresses, func(a string) bool {
				_, err := netip.ParseAddr(a)
				return err != nil
			})
		}
	}
}

// validWindows checks a Windows module's finding: settings of that module
// in known states, owners and reasons from winpolicy, text within limits.
func (f WindowsFinding) validWindows(module string) bool {
	if len(f.Settings) > maxSettings || len(f.Managed) > maxSettings || !fewItems(f.Notes) ||
		!slices.Contains([]string{"", "in_place", "all"}, f.SettingsOmitted) {
		return false
	}
	known := func(id string) bool {
		i := slices.IndexFunc(windowsSettings, func(s windowsSetting) bool { return s.ID == id })
		return i >= 0 && windowsSettings[i].Module == module
	}
	for _, s := range f.Settings {
		if s.Outcome != "" && !slices.Contains(settingOutcomes, s.Outcome) || !shortText(s.Before, maxSettingText) {
			return false
		}
		if _, err := time.Parse(time.RFC3339, s.ChangedAt); s.ChangedAt != "" && err != nil {
			return false
		}
		if !known(s.ID) || !slices.Contains(settingStates, s.State) || !shortText(s.Item, 64) ||
			!shortText(s.Want, maxSettingText) || len(s.Reasons) > len(winpolicy.Reasons) ||
			(s.MDM != nil && !shortText(s.MDM.CSP, maxSettingText)) {
			return false
		}
		for _, r := range s.Reasons {
			if !slices.Contains(winpolicy.Reasons, r) {
				return false
			}
		}
	}
	for _, m := range f.Managed {
		if (!known(m.ID) && m.ID != module) || !slices.Contains(winpolicy.Owners, m.Owner) ||
			!slices.Contains([]string{"in_place", "managed_elsewhere"}, m.State) || !shortText(m.Item, 64) {
			return false
		}
	}
	if h := f.Harvest; h != nil && (!slices.Contains([]string{"firewall", "lsa-protection"}, module) || !h.valid()) {
		return false
	}
	if e := f.Exposure; e != nil {
		if module != "accounts" || len(e.Accounts) > maxExposureItems || len(e.Addresses) > maxExposureItems ||
			len(e.Bursts) > maxExposureItems {
			return false
		}
		// A time, or why there is none; never both.
		if e.Since == nil {
			if e.SinceReason == "" {
				return false
			}
		} else if _, err := time.Parse(time.RFC3339Nano, *e.Since); err != nil || e.SinceReason != "" {
			return false
		}
	}
	return true
}

// onlySettings reports whether every setting listed is one of ids: a job
// for single settings reports no others.
func (f WindowsFinding) onlySettings(ids []string) bool {
	return !slices.ContainsFunc(f.Settings, func(s HardeningSetting) bool { return !slices.Contains(ids, s.ID) })
}

// ValidAccountName says whether a name is allowed as the new name of a built-in account.
func ValidAccountName(s string) bool { return accountName.MatchString(s) }

// Package library is the control library of ADR-0078: controls as data,
// written by EasyRMM. The Windows and Linux controls are generated from the
// settings lists of the hardening scripts (ADR-0054, ADR-0051), so each
// names a setting the script checks, and Validate proves it.
package library

import (
	"bytes"
	"encoding/json"
	"fmt"
	"regexp"
	"slices"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/compliance"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/grouppolicy"
)

// File is a controls file of the content package: one library pack.
type File struct {
	Library  Header               `json:"library"`
	Controls []compliance.Control `json:"controls"`
}

// Header names the library pack a file is.
type Header struct {
	Key          string           `json:"key"`
	Version      string           `json:"version"`
	Title        string           `json:"title"`
	LicenceClass compliance.Class `json:"licence_class"`
	SourceID     string           `json:"source_id"`
	ReviewState  string           `json:"review_state"`
}

// Parse reads a controls file, refusing unknown fields.
func Parse(b []byte) (File, error) {
	var f File
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&f); err != nil {
		return File{}, err
	}
	return f, nil
}

var controlID = regexp.MustCompile(`^[a-z][a-z0-9.-]{2,95}$`)

const (
	authoredOn = "2026-11-26"
	author     = "EasyRMM"
)

type moduleInfo struct {
	severity string
	tier     string // Linux only; Windows tiers come from the script's list
}

var windowsModules = map[string]moduleInfo{
	"accounts": {severity: "medium"}, "firewall": {severity: "high"}, "defender": {severity: "high"},
	"asr": {severity: "medium"}, "smb": {severity: "high"}, "smb-signing": {severity: "medium"},
	"ntlm": {severity: "high"}, "wdigest": {severity: "high"}, "lsa-protection": {severity: "high"},
	"name-resolution": {severity: "medium"}, "powershell": {severity: "medium"}, "rdp": {severity: "high"},
	"uac": {severity: "medium"}, "autoplay": {severity: "low"}, "anonymous": {severity: "high"},
	"winrm": {severity: "medium"}, "printing": {severity: "medium"}, "features": {severity: "medium"},
	"tls": {severity: "high"}, "audit": {severity: "medium"}, "device-guard": {severity: "medium"},
	"bitlocker": {severity: "high"}, "laps": {severity: "high"},
	// ADR-0078, C3.
	"session": {severity: "medium"}, "removable": {severity: "medium"}, "mobile-code": {severity: "medium"},
	"rights": {severity: "medium"}, "time": {severity: "medium"}, "app-control": {severity: "high"},
	"office": {severity: "medium"},
	// ADR-0078, C4.
	"dc": {severity: "high"},
}

var linuxModules = map[string]moduleInfo{
	"ssh": {"high", compliance.TierWorkflow}, "firewall": {"high", compliance.TierDangerous},
	"fail2ban": {"medium", compliance.TierWorkflow}, "kernel": {"medium", compliance.TierWorkflow},
	"audit": {"medium", compliance.TierReversible}, "permissions": {"medium", compliance.TierWorkflow},
	"services": {"medium", compliance.TierWorkflow}, "kernel-modules": {"medium", compliance.TierWorkflow},
	"sudo": {"medium", compliance.TierWorkflow}, "time": {"low", compliance.TierReversible},
	"shared-memory": {"medium", compliance.TierWorkflow}, "usb-storage": {"medium", compliance.TierWorkflow},
	"mac": {"high", compliance.TierDangerous}, "integrity": {"low", compliance.TierReversible},
	"lockout": {"medium", compliance.TierReport},
	// ADR-0082, P2: state posture reads; each only reports.
	"luks": {"high", compliance.TierReport}, "host-firewall": {"high", compliance.TierReport},
	"selinux-apparmor": {"medium", compliance.TierReport}, "auto-updates": {"medium", compliance.TierReport},
}

var windowsTiers = [...]string{compliance.TierReport, compliance.TierReversible, compliance.TierWorkflow, compliance.TierDangerous}

// reportOnlyAdvice is what to do about a Windows control that has no setting
// to change, in place of the general text (ADR-0078, C3).
var reportOnlyAdvice = map[string]string{ //nolint:gosec // advice texts, not credentials
	"session-legal-caption":   "Write the title your organization's policy requires and set it in Group Policy (Interactive logon: message title for users attempting to log on). EasyRMM does not write the text for you.",
	"session-legal-text":      "Write the text your organization's policy requires and set it in Group Policy (Interactive logon: message text for users attempting to log on). EasyRMM does not write the text for you.",
	"rights-debug":            "Remove the accounts that should not hold this right in Group Policy (User Rights Assignment). A wrong change can lock people out, so EasyRMM only reports it.",
	"rights-take-ownership":   "Remove the accounts that should not hold this right in Group Policy (User Rights Assignment). EasyRMM only reports it.",
	"rights-load-driver":      "Remove the accounts that should not hold this right in Group Policy (User Rights Assignment). EasyRMM only reports it.",
	"rights-act-as-os":        "Remove every account from this right in Group Policy (User Rights Assignment). EasyRMM only reports it.",
	"rights-remote-logon":     "Narrow the groups allowed to sign in through Remote Desktop in Group Policy (User Rights Assignment). A wrong change can lock people out, so EasyRMM only reports it.",
	"rights-security-log":     "Remove the accounts that should not manage the auditing and security log in Group Policy (User Rights Assignment). EasyRMM only reports it.",
	"rights-audit-generate":   "Remove the accounts that should not generate security audits in Group Policy (User Rights Assignment). EasyRMM only reports it.",
	"rights-local-admins":     "Remove the accounts that do not need administrator rights from the local Administrators group, or manage the group with Restricted Groups or an account protection policy. EasyRMM only reports it.",
	"time-service-running":    "Start the Windows Time service and set it to start on its own, or run another time service on purpose and record it. EasyRMM only reports it.",
	"time-source-configured":  "Point the computer at a time source: the domain hierarchy on a domain member, or NTP servers on other computers. EasyRMM only reports it.",
	"time-synchronized":       "Find why the computer has not synchronized (a blocked UDP port 123, a stopped service or an unreachable source) and fix it. EasyRMM only reports it.",
	"app-control-enforced":    "Write an App Control for Business or AppLocker policy in audit mode first, review what it would block, then enforce it. EasyRMM only reports it.",
	"lockout-faillock-active": "Turn pam_faillock on with authselect (RHEL, Fedora) or pam-auth-update (Debian, Ubuntu). A wrong change to the sign-in stack can lock everyone out, so EasyRMM only reports it.",
	"lockout-deny-threshold":  "Set deny to a number from 1 to 10 in /etc/security/faillock.conf. EasyRMM only reports it.",
	// ADR-0082, P2.
	"luks-root-encrypted":        "Reinstall with disk encryption, or move the system to a LUKS volume. Encrypting a disk in place can lose data, so EasyRMM only reports it.",
	"host-firewall-running":      "Install and start a host firewall (ufw on Debian and Ubuntu, firewalld on RHEL and Fedora), and allow the ports in use first. A wrong change can cut off remote access, so EasyRMM only reports it.",
	"host-firewall-enabled":      "Enable the firewall's unit so that it starts at boot (systemctl enable). EasyRMM only reports it.",
	"host-firewall-default-deny": "Set the firewall's default for incoming traffic to deny (ufw default deny incoming, or a firewalld zone with the default or DROP target), after allowing the ports in use. EasyRMM only reports it.",
	"selinux-apparmor-enforcing": "Set SELinux to enforcing (RHEL, Fedora) or install and enable AppArmor with its profiles (Debian, Ubuntu). A mode that stops a service is found by running permissive first. EasyRMM only reports it here; the mac module applies it with guards.",
	"auto-updates-enabled":       "Install unattended-upgrades (Debian, Ubuntu) or dnf-automatic (RHEL, Fedora), schedule it, and let it install updates. EasyRMM only reports it; the EasyPatch connector schedules updates too.",
	"office-internet-macros":     "Block macros in files from the internet for each Office application (Group Policy, Office administrative templates). EasyRMM only reports it.",
	// ADR-0078, C4.
	"dc-ldap-signing":           "Set Domain controller: LDAP server signing requirements to Require signing in the Default Domain Controllers Policy. Clients that send unsigned binds stop working, so check the directory's LDAP events first. EasyRMM only reports it.",
	"dc-ldap-channel-binding":   "Set Domain controller: LDAP server channel binding token requirements to Always in the Default Domain Controllers Policy. Older clients that cannot bind to the channel stop working. EasyRMM only reports it.",
	"dc-kerberos-types":         "Set Network security: Configure encryption types allowed for Kerberos to AES128 and AES256 only in Group Policy, after finding what still uses RC4. EasyRMM only reports it.",
	"dc-kdc-default-types":      "Set the KDC's DefaultDomainSupportedEncTypes to AES only after finding which accounts and services still need RC4. EasyRMM only reports it.",
	"dc-krbtgt-age":             "Reset the krbtgt password twice, with the time the domain's tickets live between the two resets, using Microsoft's published procedure. A wrong reset breaks sign-in domain-wide, so EasyRMM only reports it.",
	"dc-dsrm-logon":             "Remove DsrmAdminLogonBehavior, or set it to 0, so that the restore mode account signs in only while the controller is in restore mode. EasyRMM only reports it.",
	"dc-password-length":        "Raise the minimum password length in the Default Domain Policy. A change applies to every account at its next password change. EasyRMM only reports it.",
	"dc-password-complexity":    "Turn on Password must meet complexity requirements in the Default Domain Policy. EasyRMM only reports it.",
	"dc-password-history":       "Raise Enforce password history in the Default Domain Policy. EasyRMM only reports it.",
	"dc-lockout-threshold":      "Set Account lockout threshold in the Default Domain Policy to a number from 1 to 10. A low number can lock out people and services with an old saved password, so EasyRMM only reports it.",
	"dc-lockout-duration":       "Set Account lockout duration in the Default Domain Policy to at least 15 minutes, or to 0 for an administrator to unlock. EasyRMM only reports it.",
	"dc-domain-admins":          "Remove the accounts that do not need to administer the whole domain from Domain Admins, and use delegated rights for the rest. EasyRMM only reports it.",
	"dc-enterprise-admins":      "Keep Enterprise Admins empty except when a forest-wide change is under way; add an account for the change and remove it after. EasyRMM only reports it.",
	"dc-schema-admins":          "Keep Schema Admins empty except while the schema is being changed; add an account for the change and remove it after. EasyRMM only reports it.",
	"dc-administrators":         "Remove the accounts that do not need to administer the domain controllers from the domain's Administrators group. EasyRMM only reports it.",
	"dc-stale-accounts":         "Review the accounts that have not signed in and disable or delete the ones nobody uses. EasyRMM reports the count and does not name them; the Active Directory page lists accounts.",
	"dc-password-never-expires": "Review the accounts whose password never expires; give people's accounts an expiry, and move services to group managed service accounts. EasyRMM reports the count and does not name them.",
	"dc-time-hierarchy":         "Point the PDC emulator at outside time servers (w32tm /config /manualpeerlist) and leave the other controllers on the domain hierarchy. EasyRMM only reports it.",
	"dc-replication":            "Find why replication fails (a stopped service, a blocked port, a controller that was off longer than the tombstone lifetime) with the directory's own tools. EasyRMM only reports it.",
	"dc-sysvol":                 "Start DFS Replication, and check that SYSVOL and NETLOGON are shared; if they are not, repair SYSVOL with Microsoft's procedure. EasyRMM only reports it.",
	"dc-backup":                 "Back up the directory's system state with Windows Server Backup or the backup product in use, and keep a copy off the domain. EasyRMM only reports it.",
}

// GenerateWindows builds the Windows library from windows-settings.json.
func GenerateWindows() File {
	f := File{Library: Header{Key: "library-windows", Version: "2026.1", Title: "Windows controls",
		LicenceClass: compliance.ClassOriginal, SourceID: "easyrmm-hardening", ReviewState: compliance.ReviewNone}}
	for _, s := range jobs.WindowsSettingCatalog() {
		tier := windowsTiers[s.Tier]
		rest := strings.TrimPrefix(s.ID, s.Module+"-")
		c := base("win."+s.Module+"."+rest, s, tier, compliance.PlatformWindows, windowsModules[s.Module].severity)
		scopes := []string{"any"}
		if s.Client {
			scopes = []string{"workstation"}
		} else if s.DomainControllerOnly {
			scopes = []string{"domain_controller"}
		} else if s.NotDomainController {
			scopes = []string{"workstation", "member_server"}
		}
		c.Scopes = scopes
		if s.ID == "bitlocker-protected" {
			bitlockerFix(&c)
		}
		if w, ok := grouppolicy.DCRegistrySettings[s.ID]; ok {
			dcFix(&c, s.ID, w)
		}
		platform := map[string]any{"os": "windows"}
		if s.MinBuild > 0 {
			platform["min_build"] = s.MinBuild
		}
		c.Platforms = raw(platform)
		if t, ok := reportOnlyAdvice[s.ID]; ok {
			c.Remediation = t
		}
		c.NeedsRestart = s.Module == "lsa-protection" || s.Module == "device-guard" || s.ID == "session-fips"
		if s.Option != "" {
			c.Preconditions = []string{"option:" + s.Option}
		}
		if s.Cite != "" {
			c.Detect = raw(map[string]any{"summary": detectText(s), "stig_relation": s.Cite})
		}
		f.Controls = append(f.Controls, c)
	}
	f.Controls = append(f.Controls, winmodControls()...)
	for i := range f.Controls {
		if v, ok := windowsVersions[f.Controls[i].ID]; ok {
			f.Controls[i].Version = v
		}
	}
	return f
}

// windowsVersions holds the version of each Windows control whose definition changed after it was released under
// version 1. A control's version is fixed once released (the loader refuses a changed body under an old version, and
// released_hashes.json in the content directory records every released body), so a change to a control is a new version
// here, never an edit under the old one. Controls not listed are version 1.
var windowsVersions = map[string]int{
	"win.bitlocker.protected":     2, // fix handed to the BitLocker module's enable action (rc.15)
	"win.dc.ldap-signing":         2, // fix through EasyRMM's own GPO (rc.15)
	"win.dc.ldap-channel-binding": 2,
	"win.dc.kerberos-types":       2,
	"win.dc.kdc-default-types":    2,
}

// bitlockerFix hands the BitLocker control to the BitLocker module's enable action (ADR-0081): the fix queue's agreement,
// step-up and audit, then the module's own flow, which escrows the recovery key to the server and confirms it is
// stored before it encrypts, and refuses a computer with no TPM. The hardening script only reads BitLocker.
func bitlockerFix(c *compliance.Control) {
	c.ApplySupported, c.RiskTier, c.UndoKind = true, compliance.TierDangerous, compliance.UndoNone
	c.WarningID = "warn.t3.bitlocker.v1"
	c.ApplyRef, c.UndoRef = raw(map[string]any{"kind": "winmod", "module": "bitlocker", "action": "bitlocker.enable"}), json.RawMessage("null")
	c.Remediation = "Turn BitLocker on for the system drive from the fix queue or the computer's BitLocker tab. The recovery key is escrowed to the server first, and the drive is encrypted only after the server confirms it holds the key."
	c.Preconditions = []string{
		"The computer has a TPM that is present, enabled and ready. Without one nothing is changed.",
		"The recovery key is escrowed to EasyRMM and checked before the drive is encrypted. If that fails, nothing is encrypted.",
	}
}

// dcFix hands a registry-based domain controller control to the Group Policy module's compliance action (ADR-0078, amended
// 2026-12-04). The fix never edits the Default Domain Policy or the Default Domain Controllers Policy: it writes the value with
// Set-GPRegistryValue into EasyRMM's own GPO, created if missing and linked to the Domain Controllers OU, and only on the controller
// chosen for the domain. The preconditions are the preview: they say exactly what is written and where.
func dcFix(c *compliance.Control, setting string, w grouppolicy.DCRegistryWrite) {
	c.ApplySupported, c.RiskTier, c.UndoKind = true, compliance.TierDangerous, compliance.UndoNone
	c.WarningID = "warn.t3.dc.v1"
	c.ApplyRef, c.UndoRef = raw(map[string]any{"kind": "winmod", "module": "group_policy", "action": grouppolicy.DCActionName, "setting": setting}), json.RawMessage("null")
	c.Remediation = "Apply the fix from the fix queue, on the controller chosen for the domain: it writes the value into the GPO \"" + grouppolicy.DCComplianceGPO + "\"."
	c.Preconditions = []string{
		fmt.Sprintf("Writes %s\\%s = %d (DWord) into the GPO \"%s\", which is created if it is missing and linked to the Domain Controllers OU. The Default Domain Policy and the Default Domain Controllers Policy are not edited.", w.Key, w.Name, w.Value, grouppolicy.DCComplianceGPO),
		"It reaches every domain controller at the next Group Policy refresh. Done only on the controller chosen for the domain.",
	}
}

// GenerateLinux builds the Linux library from linux-settings.json.
func GenerateLinux() File {
	f := File{Library: Header{Key: "library-linux", Version: "2026.1", Title: "Linux controls",
		LicenceClass: compliance.ClassOriginal, SourceID: "easyrmm-hardening", ReviewState: compliance.ReviewNone}}
	for _, s := range jobs.LinuxSettingCatalog() {
		m := linuxModules[s.Module]
		rest := strings.TrimPrefix(s.ID, s.Module+"-")
		c := base("linux."+s.Module+"."+rest, s, m.tier, compliance.PlatformLinux, m.severity)
		if t, ok := reportOnlyAdvice[s.ID]; ok {
			c.Remediation = t
		}
		c.Scopes = []string{"any"}
		c.Platforms = raw(map[string]any{"os": "linux"})
		f.Controls = append(f.Controls, c)
	}
	return f
}

// winmodControl builds a control the winmod executor reads: the stored result of a Windows module's read action,
// judged by one fact in it (ADR-0078, section 4). It is report-only, as the module's reads are; where it has no fix it
// says what a person does.
func winmodControl(id, title, severity string, ref compliance.WinmodRef, remediation string) compliance.Control {
	return compliance.Control{
		ID: id, Version: 1, Title: title, Description: title + ".", Platforms: raw(map[string]any{"os": "windows"}),
		Scopes: []string{"domain_controller"}, Severity: severity,
		Executor: compliance.ExecWinmod, ExecutorRef: raw(ref),
		Detect:         raw(map[string]any{"summary": "Read from the " + ref.Module + " module's " + ref.Action + " result, for the controller chosen for the domain."}),
		Expected:       raw(map[string]any{"state": compliance.StateInPlace}),
		ApplySupported: false, UndoKind: compliance.UndoNone, RiskTier: compliance.TierReport, Preconditions: []string{},
		Author: author, LicenceClass: compliance.ClassOriginal, ReviewState: compliance.ReviewNone,
		ApplyRef: json.RawMessage("null"), UndoRef: json.RawMessage("null"), Remediation: remediation,
		Provenance: compliance.Provenance{
			Author: author, AuthoredOn: authoredOn,
			Method:   "written from vendor documentation and observed behavior of the directory; the check is EasyRMM's own Active Directory read",
			Sources:  []compliance.Locate{{SourceID: "easyrmm-hardening", Locator: "active directory module " + ref.Action}},
			Reviewer: "pending second-person review", LicenceClass: compliance.ClassOriginal,
		},
	}
}

// winmodControls are the controls the winmod executor reads. They are the findings of the Active Directory module's
// health read that the hardening module "dc" does not read itself (it reads replication, SYSVOL and the rest on the
// controller; these are read through the chosen controller by the directory's own tools).
func winmodControls() []compliance.Control {
	return []compliance.Control{
		winmodControl("win.ad.fsmo-roles", "Every operations master role has a holder", "high",
			compliance.WinmodRef{Module: "active_directory", Action: "health_read", Path: "checks[name=fsmo].state", Op: compliance.OpCheckOK},
			"Seize or transfer the operations master role that has no holder, with the directory's own tools, from a healthy controller. EasyRMM only reports it."),
		winmodControl("win.ad.services-running", "The services a domain controller needs are running", "high",
			compliance.WinmodRef{Module: "active_directory", Action: "health_read", Path: "checks[name=services].state", Op: compliance.OpCheckOK},
			"Start the stopped directory service, and find why it stopped. EasyRMM only reports it."),
	}
}

func detectText(s jobs.SettingInfo) string {
	return "Read by the EasyRMM Windows hardening check, module " + s.Module + ", setting " + s.ID + "."
}

func raw(v any) json.RawMessage {
	b, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	return b
}

// base fills what every generated control shares.
func base(id string, s jobs.SettingInfo, tier, platform, severity string) compliance.Control {
	apply := tier != compliance.TierReport
	ref := raw(compliance.HardeningRef{Platform: platform, Module: s.Module, Setting: s.ID})
	c := compliance.Control{
		ID: id, Version: 1, Title: s.What, Description: s.What + ".", Severity: severity,
		Executor: compliance.ExecHardening, ExecutorRef: ref,
		Detect:         raw(map[string]any{"summary": "Read by the EasyRMM " + platform + " hardening check, module " + s.Module + ", setting " + s.ID + "."}),
		Expected:       raw(map[string]any{"state": compliance.StateInPlace}),
		ApplySupported: apply, UndoKind: compliance.UndoNone, RiskTier: tier, Preconditions: []string{},
		Author: author, LicenceClass: compliance.ClassOriginal, ReviewState: compliance.ReviewNone,
		ApplyRef: json.RawMessage("null"), UndoRef: json.RawMessage("null"),
		Remediation: "Make this true: " + s.What + ". The hardening page applies it for you and can put the old value back.",
		Provenance: compliance.Provenance{
			Author: author, AuthoredOn: authoredOn,
			Method:   "written from vendor documentation and observed behavior of the setting; the check is EasyRMM's own hardening script",
			Sources:  []compliance.Locate{{SourceID: "easyrmm-hardening", Locator: platform + " hardening setting " + s.ID}},
			Reviewer: "pending second-person review", LicenceClass: compliance.ClassOriginal,
		},
	}
	if apply {
		c.UndoKind = compliance.UndoRestore
		c.WarningID = "warn." + strings.ToLower(tier) + ".v1"
		job := func(mode string) json.RawMessage {
			m := map[string]any{"kind": "hardening", "mode": mode, "platform": platform, "modules": []string{s.Module}}
			if platform == compliance.PlatformWindows {
				m["settings"] = []string{s.ID}
			}
			return raw(m)
		}
		c.ApplyRef, c.UndoRef = job("apply"), job("undo")
	} else {
		c.Remediation = "There is no setting to change for this: " + s.What + ". Check it by hand and record what you found."
	}
	return c
}

// Index maps control ids to controls.
type Index map[string]compliance.Control

// Build merges library files into an index, refusing a repeated id.
func Build(files ...File) (Index, error) {
	idx := Index{}
	for _, f := range files {
		for _, c := range f.Controls {
			if _, dup := idx[c.ID]; dup {
				return nil, fmt.Errorf("library: control %s is in two files", c.ID)
			}
			idx[c.ID] = c
		}
	}
	return idx, nil
}

// Validate checks a library file: each control is well formed and names a
// real check. For a hardening control that is a setting in the scripts'
// own lists, in the module it says.
func Validate(f File) []error {
	var errs []error
	add := func(c compliance.Control, format string, a ...any) {
		errs = append(errs, fmt.Errorf("control %s: %s", c.ID, fmt.Sprintf(format, a...)))
	}
	win := catalog(jobs.WindowsSettingCatalog())
	lin := catalog(jobs.LinuxSettingCatalog())
	seen := map[string]bool{}
	if !f.Library.LicenceClass.Valid() {
		errs = append(errs, fmt.Errorf("library %s: unknown licence class %q", f.Library.Key, f.Library.LicenceClass))
	}
	for _, c := range f.Controls {
		switch {
		case !controlID.MatchString(c.ID):
			add(c, "not a valid id")
		case seen[c.ID]:
			add(c, "listed twice")
		}
		seen[c.ID] = true
		if c.Version < 1 {
			add(c, "version below 1")
		}
		if !slices.Contains([]string{"info", "low", "medium", "high", "critical"}, c.Severity) {
			add(c, "unknown severity %q", c.Severity)
		}
		if !slices.Contains([]string{compliance.TierReport, compliance.TierReversible, compliance.TierWorkflow, compliance.TierDangerous}, c.RiskTier) {
			add(c, "unknown risk tier %q", c.RiskTier)
		}
		if !c.LicenceClass.Valid() || c.ReviewState != compliance.ReviewNone && c.ReviewState != compliance.ReviewNeeded {
			add(c, "licence class or review state not valid")
		}
		if c.LicenceClass.Rank() > f.Library.LicenceClass.Rank() {
			add(c, "licence class %s is more restrictive than its library's %s", c.LicenceClass, f.Library.LicenceClass)
		}
		if c.Provenance.DerivedFromContent || c.Provenance.Author == "" || c.Author == "" || c.Provenance.LicenceClass != c.LicenceClass {
			add(c, "provenance must name the author, assert derived_from_content false and repeat the licence class")
		}
		if c.ApplySupported && (c.WarningID == "") {
			add(c, "a fix needs a warning id")
		}
		if c.RiskTier == compliance.TierReport && c.ApplySupported {
			add(c, "a report-only control has no fix")
		}
		if c.RiskTier != compliance.TierReport && !c.ApplySupported && c.Remediation == "" {
			add(c, "no fix and no manual text")
		}
		if c.ApplySupported && (isNull(c.ApplyRef) || isNull(c.UndoRef) && c.UndoKind != compliance.UndoNone) {
			add(c, "a fix needs an apply reference, and an undo reference unless there is no undo")
		}
		if !c.ApplySupported && !isNull(c.ApplyRef) {
			add(c, "an apply reference without a fix")
		}
		if c.Executor == compliance.ExecWinmod {
			validateWinmod(c, add)
			continue
		}
		if c.Executor != compliance.ExecHardening {
			continue
		}
		var ref compliance.HardeningRef
		if err := json.Unmarshal(c.ExecutorRef, &ref); err != nil {
			add(c, "executor_ref is not a hardening reference")
			continue
		}
		cat := win
		prefix := "win."
		if ref.Platform == compliance.PlatformLinux {
			cat, prefix = lin, "linux."
		} else if ref.Platform != compliance.PlatformWindows {
			add(c, "unknown platform %q", ref.Platform)
			continue
		}
		module, ok := cat[ref.Setting]
		switch {
		case !ok:
			add(c, "names setting %q, which no hardening check reads", ref.Setting)
		case module != ref.Module:
			add(c, "setting %q is in module %q, not %q", ref.Setting, module, ref.Module)
		case !strings.HasPrefix(c.ID, prefix+ref.Module+"."):
			add(c, "id does not start with %s%s.", prefix, ref.Module)
		}
	}
	return errs
}

// validateWinmod checks a winmod control's reference: a module and action, a path, a known way to judge it, no fix.
func validateWinmod(c compliance.Control, add func(compliance.Control, string, ...any)) {
	var ref compliance.WinmodRef
	if err := json.Unmarshal(c.ExecutorRef, &ref); err != nil || ref.Module == "" || ref.Action == "" || ref.Path == "" {
		add(c, "executor_ref is not a module, an action and a path")
		return
	}
	if !slices.Contains([]string{compliance.OpEq, compliance.OpLte, compliance.OpGte, compliance.OpCheckOK}, ref.Op) {
		add(c, "unknown way to judge the fact: %q", ref.Op)
	}
	if ref.Op != compliance.OpCheckOK && ref.Want == nil {
		add(c, "op %s needs a value to compare with", ref.Op)
	}
	if c.ApplySupported {
		add(c, "a winmod control has no fix")
	}
}

func isNull(b json.RawMessage) bool { return len(b) == 0 || string(b) == "null" }

func catalog(l []jobs.SettingInfo) map[string]string {
	m := make(map[string]string, len(l))
	for _, s := range l {
		m[s.ID] = s.Module
	}
	return m
}

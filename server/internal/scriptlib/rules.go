package scriptlib

import (
	"errors"
	"fmt"
	"regexp"
	"strings"
)

// The rules a built-in script's text is held to. They are tripwires, not a
// review: every script is read by a person and run on a real computer
// before it ships (ADR-0094). What they catch is a script that drifts from
// the library's form, or that does one of the things no built-in script
// does.

// refused are things no built-in script does, whatever it is for, with the
// reason shown to whoever adds one.
type refusal struct {
	re  *regexp.Regexp
	why string
}

var refusedEverywhere = []refusal{
	{regexp.MustCompile(`(?i)\bFromBase64String\b|\s-(?:enc|EncodedCommand)\b|\bbase64\s+(?:-d|--decode)\b`), "it hides what it runs in an encoding"},
}

var refusedWindows = []refusal{
	// Code that is not in the script.
	{regexp.MustCompile(`(?i)\bInvoke-Expression\b|(?:^|[\s|;(])iex(?:[\s(]|$)`), "it runs text as code (Invoke-Expression)"},
	{regexp.MustCompile(`(?i)\bDownloadString\b|\bDownloadFile\b|\bStart-BitsTransfer\b`), "it downloads files"},
	{regexp.MustCompile(`(?i)\bSet-ExecutionPolicy\b`), "it changes the computer's execution policy"},
	{regexp.MustCompile(`(?i)\bInstall-Module\b|\bInstall-PackageProvider\b|\bInstall-Script\b`), "it installs PowerShell modules from the internet"},
	{regexp.MustCompile(`(?i)\bWin32_Product\b`), "it asks Windows Installer about every installed product, which makes it check and repair each one"},
	// Protection that is turned off or worked around.
	{regexp.MustCompile(`(?i)\b(?:Set|Add|Remove)-MpPreference\b`), "it changes Microsoft Defender's settings or exclusions"},
	{regexp.MustCompile(`(?i)DisableRealtimeMonitoring|DisableAntiSpyware|DisableBehaviorMonitoring`), "it turns Microsoft Defender's protection off"},
	{regexp.MustCompile(`(?i)advfirewall\s+set\s+\S+\s+state\s+off|Set-NetFirewallProfile\b[^\n]*-Enabled\s+(?:\$?false|0)\b`), "it turns the firewall off"},
	// A write with the value's name on the same line; reading it is how a script reports on it.
	{regexp.MustCompile(`(?i)\b(?:Set-ItemProperty|New-ItemProperty|Remove-ItemProperty|reg(?:\.exe)?\s+(?:add|delete|import))\b[^\n]*\b(?:EnableLUA|ConsentPromptBehaviorAdmin|PromptOnSecureDesktop)\b`), "it changes User Account Control"},
	{regexp.MustCompile(`(?i)\bClear-EventLog\b|\bwevtutil(?:\.exe)?\s+(?:cl|clear-log)\b|\bRemove-EventLog\b`), "it clears event logs"},
	{regexp.MustCompile(`(?i)\bauditpol(?:\.exe)?\b[^\n]*/(?:set|clear|remove)\b`), "it changes the audit policy"},
	// Secrets.
	{regexp.MustCompile(`(?i)-AsPlainText\b`), "it handles a password as text"},
	{regexp.MustCompile(`(?i)\bnet(?:1)?(?:\.exe)?\s+user\s+\S+\s+\S+\s+/add\b|\bNew-LocalUser\b|\bSet-LocalUser\b[^\n]*-Password\b`), "it sets an account's password, which a script's arguments and output are no place for"},
	{regexp.MustCompile(`(?i)key\s*=\s*clear`), "it reads saved Wi-Fi passwords"},
	// Get-BitLockerVolume loads the recovery password into the objects it
	// returns, whether or not a script names the property: the
	// Win32_EncryptableVolume class gives the kinds of protector without it.
	{regexp.MustCompile(`(?i)\bRecoveryPassword\b|\bGet-BitLockerVolume\b|manage-bde(?:\.exe)?\s[^\n]*-protectors\s+-get\b`), "it reads BitLocker recovery passwords, which EasyRMM keeps in its keystore"},
	// Reading the credential store, not naming its process: a script that
	// ends processes names lsass to refuse it.
	{regexp.MustCompile(`(?i)\bsekurlsa\b|\bmimikatz\b|\bMiniDumpWriteDump\b|\bcomsvcs(?:\.dll)?\b[^\n]*\bMiniDump\b|\bprocdump(?:64)?(?:\.exe)?\b[^\n]*\blsass\b|\blsass\b[^\n]*\.dmp\b|\bcmdkey(?:\.exe)?\s+/list\b|\bvaultcmd\b`), "it reads stored credentials"},
	// Disks.
	{regexp.MustCompile(`(?i)\bFormat-Volume\b|\bClear-Disk\b|\bRemove-Partition\b|\bInitialize-Disk\b|\bdiskpart(?:\.exe)?\b|\bcipher(?:\.exe)?\s+/w\b|\bbcdedit(?:\.exe)?\b[^\n]*/(?:set|delete|deletevalue)\b`), "it changes disks, partitions or the boot configuration"},
	// Windows updates are the patching engine's (docs/operations/scripts-and-jobs.md).
	{regexp.MustCompile(`(?i)\b(?:Install-WindowsUpdate|Get-WUInstall|Install-WUUpdates|Invoke-WUJob|Add-WindowsPackage)\b|\bCreateUpdateInstaller\b|\busoclient(?:\.exe)?\s+(?:StartInstall|ScanInstallWait|ResumeUpdate)\b|\bwuauclt(?:\.exe)?\b[^\n]*/updatenow\b|\bwusa(?:\.exe)?\b[^\n]*\.msu\b|\bdism(?:\.exe)?\b[^\n]*/add-package\b`), "it installs Windows updates, which is the patching engine's work"},
	{regexp.MustCompile(`(?i)\b(?:Set-ItemProperty|New-ItemProperty|Remove-ItemProperty|Set-Item|New-Item|Remove-Item|reg(?:\.exe)?\s+(?:add|delete|import))\b[^\n]*Policies\\Microsoft\\Windows\\WindowsUpdate\b`), "it changes the Windows Update policy, which is the patching engine's"},
}

var refusedLinux = []refusal{
	{regexp.MustCompile(`(?:curl|wget)\b[^\n|]*\|\s*(?:sudo\s+)?(?:ba|z|da)?sh\b`), "it pipes a download into a shell"},
	{regexp.MustCompile(`(?m)(?:^|[\s;&|(])eval\s`), "it runs text as code (eval)"},
	{regexp.MustCompile(`\bsetenforce\s+0\b|SELINUX=(?:disabled|permissive)`), "it turns SELinux off"},
	{regexp.MustCompile(`\bufw\s+disable\b|systemctl\s+(?:stop|disable|mask)\s+[^\n]*\b(?:firewalld|ufw|nftables|apparmor|auditd)\b|\biptables\s+-F\b|\bnft\s+flush\b`), "it turns the firewall or a protection off"},
	{regexp.MustCompile(`\bchpasswd\b|\bpasswd\s+(?:--stdin\b|-[a-zA-Z]*d)|\busermod\s+[^\n]*(?:-p|--password)\b`), "it sets or removes an account's password"},
	{regexp.MustCompile(`/etc/shadow|\.ssh/id_[a-z0-9]+(?:[^.a-z0-9]|$)|authorized_keys\s*<<|>>\s*\S*authorized_keys`), "it reads password hashes or private keys, or adds a login key"},
	{regexp.MustCompile(`\bchmod\s+(?:-R\s+)?0?777\b`), "it makes files writable by everyone"},
	{regexp.MustCompile(`\bmkfs(?:\.[a-z0-9]+)?\b|\bdd\s+[^\n]*\bof=/dev/|\bwipefs\b|\bparted\b|\bfdisk\s+(?:[^-\s]|-[^l])`), "it changes disks or partitions"},
	{regexp.MustCompile(`\bhistory\s+-c\b|>\s*/var/log/|\btruncate\s+[^\n]*/var/log/|\brm\s+[^\n]*/var/log/`), "it removes logs"},
	// The operating system's updates are the patching engine's.
	{regexp.MustCompile(`\b(?:apt|apt-get)\s+(?:-\S+\s+)*(?:upgrade|dist-upgrade|full-upgrade)\b|\b(?:dnf|yum)\s+(?:-\S+\s+)*(?:upgrade|update|distro-sync)\b|\bzypper\s+(?:-\S+\s+)*(?:up|update|dup|patch)\b|\bdo-release-upgrade\b|\bunattended-upgrade\b`), "it upgrades packages, which is the patching engine's work"},
}

// onlyIn are things only the scripts of some areas do: the pattern, the
// key prefixes that may, and what it is.
type reserved struct {
	re     *regexp.Regexp
	areas  []string
	what   string
	advice string
}

// restartsComputer is what a script that restarts or shuts the computer down looks like. It is wider than a plain
// Restart-Computer: it also catches shutdown with a dash or slash option, a CIM or WMI reboot, and a -Restart switch,
// because the Hyper-V reboot hold (ADR-0099 section 14) keeps such a run back while an operation is open.
var restartsComputer = regexp.MustCompile(`(?i)\bRestart-Computer\b|\bStop-Computer\b|\bshutdown(?:\.exe)?\s+[^\n]*[-/][rsgp]\b` +
	`|\bInvoke-CimMethod\b[^\n]*\b(?:Reboot|Shutdown|Win32Shutdown)\b|\.(?:Reboot|Win32Shutdown)\(|-Restart\b`)

// stopsHyperVServices is what a script that stops or restarts one of the services a Hyper-V operation depends on looks
// like: VMMS, the compute service, the cluster service, BITS and WMI.
var stopsHyperVServices = regexp.MustCompile(`(?i)\b(?:Stop|Restart)-Service\b[^\n]*\b(?:vmms|vmcompute|clussvc|bits|winmgmt)\b` +
	`|\bnet(?:\.exe)?\s+stop\s+(?:vmms|vmcompute|clussvc|bits|winmgmt)\b`)

// RestartsComputer says whether the script's text restarts or shuts the computer down. A script that does it by any
// other means is not recognized: that is the stated limit of the hold.
func RestartsComputer(script string) bool { return restartsComputer.MatchString(script) }

// StopsHyperVServices says whether the script's text stops or restarts VMMS, the compute service, the cluster service,
// BITS or WMI.
func StopsHyperVServices(script string) bool { return stopsHyperVServices.MatchString(script) }

var reservedWindows = []reserved{
	{restartsComputer, []string{"win.power."},
		"restarts or shuts the computer down", "only the scripts of Power and restart do; others say that a restart is needed"},
	{regexp.MustCompile(`(?i)\bInvoke-WebRequest\b|\bInvoke-RestMethod\b|\bNet\.WebClient\b|\bHttpWebRequest\b|\bcurl\.exe\b|\bSystem\.Net\.Http\b`), []string{"win.network.", chocolateyInstall},
		"makes web requests", "only Network scripts that test the connection do, to the address their argument names, and Install Chocolatey, to Chocolatey's own"},
}

// chocolateyInstall is the one script that fetches the publisher's own install script and runs it (ADR-0094,
// amended: decided in review). The address is fixed in the script, not an argument. It is the only exception to
// "no code from the internet", so it is named here and the catalog says so.
const chocolateyInstall = "win.software.chocolatey-install"

var reservedLinux = []reserved{
	// The commands, not the word: /var/run/reboot-required is how a script
	// learns that a restart is needed.
	{regexp.MustCompile(`(?m)(?:^|[\s;&|(])(?:reboot|poweroff|halt)(?:[\s;)]|$)|\bshutdown\s+(?:-[rhP]\b|--(?:reboot|poweroff|halt)\b|\+|now\b)|\bsystemctl\s+(?:reboot|poweroff|halt)\b`), []string{"linux.power."},
		"restarts or shuts the computer down", "only the scripts of Power and restart do; others say that a restart is needed"},
	{regexp.MustCompile(`\bcurl\b|\bwget\b`), []string{"linux.network."},
		"makes web requests", "only Network scripts that test the connection do, to the address their argument names"},
}

var (
	psHeader   = regexp.MustCompile(`(?s)\A<#\n\.SYNOPSIS\n.+?\n#>\n`)
	psBinding  = regexp.MustCompile(`(?m)^\[CmdletBinding\((SupportsShouldProcess(?: = \$true)?)?\)\]\nparam\(`)
	psParam    = regexp.MustCompile(`(?m)^\s+(?:\[[^\]\n]+\]\s*)*\$([A-Za-z][A-Za-z0-9]*)\b`)
	shHeader   = regexp.MustCompile(`\A#!/usr/bin/env bash\n# [A-Z]`)
	pyHeader   = regexp.MustCompile(`\A#!/usr/bin/env python3\n`)
	psComments = regexp.MustCompile(`(?s)<#.*?#>`)
)

// checkBody holds a script's text to the library's form and to what no
// built-in script does.
func checkBody(s *Script) error {
	body := s.Body
	switch {
	case len(body) == 0 || len(body) > MaxBody:
		return fmt.Errorf("the script is %d bytes; it must be 1 to %d", len(body), MaxBody)
	case !strings.HasSuffix(body, "\n") || strings.HasSuffix(body, "\n\n"):
		return errors.New("the script must end with exactly one line break")
	}
	for i, line := range strings.Split(strings.TrimSuffix(body, "\n"), "\n") {
		for _, r := range line {
			if r == '\t' || r < 0x20 || r > 0x7e {
				// Windows PowerShell 5.1 reads a file without a byte order mark in
				// the computer's own code page, and a run's output is decoded from
				// it: anything but plain ASCII comes out differently by computer.
				return fmt.Errorf("line %d has a character that is not plain ASCII (or a tab, or a carriage return): %q", i+1, r)
			}
		}
		if strings.TrimRight(line, " ") != line {
			return fmt.Errorf("line %d ends in spaces", i+1)
		}
	}
	code := body
	var refused []refusal
	var reservedFor []reserved
	switch s.Platform {
	case Windows:
		refused, reservedFor = refusedWindows, reservedWindows
		if s.Shell == "powershell" {
			if err := checkPowerShell(s); err != nil {
				return err
			}
			// What a comment says is not what the script does.
			code = stripLines(psComments.ReplaceAllString(body, ""), "#")
		}
	case Linux:
		refused, reservedFor = refusedLinux, reservedLinux
		if err := checkUnix(s); err != nil {
			return err
		}
		code = stripLines(body, "#")
	}
	for _, r := range append(refusedEverywhere, refused...) {
		if m := r.re.FindString(code); m != "" {
			return fmt.Errorf("no built-in script does this: %s (%q)", r.why, strings.TrimSpace(m))
		}
	}
	for _, r := range reservedFor {
		m := r.re.FindString(code)
		if m == "" {
			continue
		}
		allowed := false
		for _, area := range r.areas {
			allowed = allowed || strings.HasPrefix(s.Key, area)
		}
		if !allowed {
			return fmt.Errorf("it %s (%q): %s", r.what, strings.TrimSpace(m), r.advice)
		}
	}
	return nil
}

// stripLines drops the lines that are only a comment.
func stripLines(text, comment string) string {
	lines := strings.Split(text, "\n")
	out := lines[:0]
	for _, line := range lines {
		if !strings.HasPrefix(strings.TrimSpace(line), comment) {
			out = append(out, line)
		}
	}
	return strings.Join(out, "\n")
}

// checkPowerShell holds a Windows PowerShell script to the library's form:
// a help block that starts the file, CmdletBinding and a param block, the
// parameters the index describes and no others, and -WhatIf where the index
// promises a dry run.
func checkPowerShell(s *Script) error {
	body := s.Body
	header := psHeader.FindString(body)
	if header == "" {
		return errors.New("a PowerShell script starts with a <# .SYNOPSIS ... #> help block")
	}
	rest := body[len(header):]
	if !strings.HasPrefix(rest, "#Requires -Version 5.1\n") {
		return errors.New("after the help block comes the line: #Requires -Version 5.1")
	}
	rest = strings.TrimPrefix(rest, "#Requires -Version 5.1\n")
	m := psBinding.FindStringSubmatchIndex(rest)
	if m == nil || m[0] != 0 {
		return errors.New("after #Requires comes [CmdletBinding()] (or [CmdletBinding(SupportsShouldProcess)]) and, on the next line, param(")
	}
	shouldProcess := m[2] >= 0
	block := rest[m[1]:]
	end := strings.Index(block, "\n)\n")
	if strings.HasPrefix(block, ")\n") {
		block, end = "", 0
	}
	if end < 0 {
		return errors.New("the param block must close with a line that is only )")
	}
	declared := map[string]bool{}
	for _, p := range psParam.FindAllStringSubmatch(block[:end], -1) {
		switch strings.ToLower(p[1]) {
		case "true", "false", "null":
		default:
			declared[strings.ToLower(p[1])] = true
		}
	}
	described := map[string]bool{}
	for _, a := range s.Arguments {
		name := strings.ToLower(a.Name)
		if name == "whatif" {
			continue
		}
		described[name] = true
		if !declared[name] {
			return fmt.Errorf("the index describes the argument -%s, which the script's param block does not declare", a.Name)
		}
	}
	for name := range declared {
		if !described[name] {
			return fmt.Errorf("the script declares the parameter $%s, which the index does not describe", name)
		}
	}
	uses := strings.Contains(rest, "$PSCmdlet.ShouldProcess(")
	switch {
	case s.DryRun && (!shouldProcess || !uses):
		return errors.New("a script with a dry run declares [CmdletBinding(SupportsShouldProcess)] and asks $PSCmdlet.ShouldProcess before each change")
	case !s.DryRun && shouldProcess:
		return errors.New("the script supports -WhatIf, which the index does not say (dryRun and the WhatIf switch)")
	}
	if !strings.Contains(rest, "$ErrorActionPreference = 'Stop'") {
		return errors.New("a PowerShell script sets $ErrorActionPreference = 'Stop', so that a failure ends the run as failed")
	}
	return nil
}

// checkUnix holds a Linux script to the library's form: the interpreter
// line, a comment that says what it is, unset variables as errors, and the
// options the index describes.
func checkUnix(s *Script) error {
	switch s.Shell {
	case "python3":
		if !pyHeader.MatchString(s.Body) {
			return errors.New("a Python script starts with #!/usr/bin/env python3")
		}
		return nil
	case "sh":
		return errors.New("built-in Linux scripts are written for bash")
	}
	if !shHeader.MatchString(s.Body) {
		return errors.New("a bash script starts with #!/usr/bin/env bash and, on the next line, a comment that says what it does")
	}
	if !strings.Contains(s.Body, "\nset -u\n") {
		return errors.New("a bash script has the line: set -u")
	}
	for _, a := range s.Arguments {
		if flag := "--" + kebab(a.Name); !strings.Contains(s.Body, flag) {
			return fmt.Errorf("the index describes the option %s, which the script does not read", flag)
		}
	}
	return nil
}

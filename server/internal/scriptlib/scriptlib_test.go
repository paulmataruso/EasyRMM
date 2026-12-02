package scriptlib

import (
	"strings"
	"testing"
	"testing/fstest"
)

// The library that ships loads, and every script in it is within what the
// scripts table and the console take.
func TestTheLibraryLoads(t *testing.T) {
	scripts, err := load(files, "library")
	if err != nil {
		t.Fatal(err)
	}
	if len(scripts) == 0 {
		t.Fatal("the library is empty")
	}
	used := map[string]int{}
	for _, s := range scripts {
		used[s.Category]++
		if s.Description == "" || !strings.HasPrefix(s.Description, s.Summary) {
			t.Errorf("%s: description %q", s.Key, s.Description)
		}
		if len(s.Body) > 64<<10 || len(s.Name) > 200 || len([]rune(s.Description)) > 2000 {
			t.Errorf("%s is beyond what a script may be", s.Key)
		}
	}
	for category := range used {
		found := false
		for _, c := range Categories {
			found = found || c == category
		}
		if !found {
			t.Errorf("category %q is not one of the library's", category)
		}
	}
	// Scripts() is what the server uses; it must not differ.
	if got := Scripts(); len(got) != len(scripts) {
		t.Errorf("Scripts() returns %d scripts, the library has %d", len(got), len(scripts))
	}
}

const goodPS = `<#
.SYNOPSIS
Does a thing.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidateRange(1, 9)]
    [int]$Days = 7,
    [Parameter(Mandatory = $true)]
    [string]$Name
)

$ErrorActionPreference = 'Stop'
Write-Output "$Name $Days"
exit 0
`

const goodSH = `#!/usr/bin/env bash
# Does a thing.
set -u
echo "$1"
`

func entry(extra string) string {
	return `[{"key": "win.test.thing", "file": "thing.ps1", "name": "Thing", "category": "Network", "shell": "powershell",
		"timeoutSeconds": 60, "effect": "read", "summary": "Does a thing."` + extra + `}]`
}

const twoArgs = `, "arguments": [
	{"name": "Days", "value": "a number", "default": "7", "description": "How far back."},
	{"name": "Name", "value": "a name", "required": true, "description": "What to look for."}]`

func lib(index, file, body string) fstest.MapFS {
	return fstest.MapFS{
		"library/windows/network/index.json": {Data: []byte(index)},
		"library/windows/network/" + file:    {Data: []byte(body)},
	}
}

func TestLoadDescribesAScript(t *testing.T) {
	scripts, err := load(lib(entry(twoArgs), "thing.ps1", goodPS), "library")
	if err != nil {
		t.Fatal(err)
	}
	if len(scripts) != 1 || scripts[0].Platform != Windows || scripts[0].Body != goodPS {
		t.Fatalf("%+v", scripts)
	}
	want := "Does a thing.\n\nRead-only: it changes nothing on the computer.\n\n" +
		"Arguments, each on its own line (name, then value on the next line):\n" +
		"-Days <a number>: How far back. Default: 7.\n" +
		"-Name <a name> (required): What to look for."
	if scripts[0].Description != want {
		t.Errorf("description:\n%s\nwant:\n%s", scripts[0].Description, want)
	}
}

func TestDescriptionsOfChecksChangesAndLinux(t *testing.T) {
	check := Script{Platform: Linux, Entry: Entry{Summary: "Looks.", Effect: EffectCheck, FailsWhen: "a disk is full", Requires: "A disk.",
		Arguments: []Argument{{Name: "ThresholdPercent", Value: "a number", Default: "10", Description: "The least."}}, Notes: "Slow on big disks."}}
	if got, want := check.describe(), "Looks.\n\nCheck: read-only. The run fails (exit code 1) when a disk is full.\n\nNeeds: A disk.\n\n"+
		"Arguments, each on its own line (name, then value on the next line):\n--threshold-percent <a number>: The least. Default: 10.\n\nSlow on big disks."; got != want {
		t.Errorf("check:\n%s\nwant:\n%s", got, want)
	}
	change := Script{Platform: Windows, Entry: Entry{Summary: "Empties it.", Effect: EffectChange, Changes: "the cache is emptied", DryRun: true,
		Arguments: []Argument{{Name: "WhatIf", Switch: true, Description: "Only says."}}}}
	if got, want := change.describe(), "Empties it.\n\nChanges the computer: the cache is emptied. With -WhatIf it only says what it would do.\n\n"+
		"Arguments, each on its own line (name, then value on the next line):\n-WhatIf: Only says."; got != want {
		t.Errorf("change:\n%s\nwant:\n%s", got, want)
	}
	plain := Script{Platform: Windows, Entry: Entry{Summary: "Shows.", Effect: EffectRead}}
	if got := plain.describe(); got != "Shows.\n\nRead-only: it changes nothing on the computer.\n\nIt takes no arguments." {
		t.Errorf("plain: %q", got)
	}
}

// What the loader refuses, by what it says.
func TestLoadRefusals(t *testing.T) {
	ps := func(code string) string { return strings.Replace(goodPS, `Write-Output "$Name $Days"`, code, 1) }
	sh := func(code string) fstest.MapFS {
		return fstest.MapFS{
			"library/linux/network/index.json": {Data: []byte(`[{"key": "linux.test.thing", "file": "thing.sh", "name": "Thing", "category": "Network",
				"shell": "bash", "timeoutSeconds": 60, "effect": "read", "summary": "Does a thing."}]`)},
			"library/linux/network/thing.sh": {Data: []byte(strings.Replace(goodSH, `echo "$1"`, code, 1))},
		}
	}
	cases := map[string]struct {
		fs   fstest.MapFS
		want string
	}{
		"an unknown field":              {lib(entry(`, "shade": "red"`), "thing.ps1", goodPS), "unknown field"},
		"a file that is not listed":     {fstest.MapFS{"library/windows/network/index.json": {Data: []byte("[]")}, "library/windows/network/stray.ps1": {Data: []byte("x")}}, "not in the folder's index.json"},
		"a listed file that is gone":    {fstest.MapFS{"library/windows/network/index.json": {Data: []byte(entry(""))}}, "thing.ps1"},
		"a folder without an index":     {fstest.MapFS{"library/windows/network/thing.ps1": {Data: []byte(goodPS)}}, "index.json"},
		"an undescribed parameter":      {lib(entry(""), "thing.ps1", goodPS), "which the index does not describe"},
		"a described, undeclared one":   {lib(entry(twoArgs+`, "notes": "x"`), "thing.ps1", goodPS), "sentences"},
		"a bad key":                     {lib(strings.Replace(entry(twoArgs), "win.test.thing", "Win.Test", 1), "thing.ps1", goodPS), "the key"},
		"a key of the other platform":   {lib(strings.Replace(entry(twoArgs), "win.test.thing", "linux.test.thing", 1), "thing.ps1", goodPS), "the key"},
		"an unknown category":           {lib(strings.Replace(entry(twoArgs), `"Network"`, `"Stuff"`, 1), "thing.ps1", goodPS), "category"},
		"PowerShell 7":                  {lib(strings.Replace(entry(twoArgs), `"powershell"`, `"pwsh"`, 1), "thing.ps1", goodPS), "shell"},
		"a short timeout":               {lib(strings.Replace(entry(twoArgs), `60`, `5`, 1), "thing.ps1", goodPS), "timeout"},
		"a summary without a stop":      {lib(strings.Replace(entry(twoArgs), `"Does a thing."`, `"Does a thing"`, 1), "thing.ps1", goodPS), "summary"},
		"a read that changes":           {lib(entry(twoArgs+`, "changes": "things"`), "thing.ps1", goodPS), "only reads"},
		"a check without failsWhen":     {lib(strings.Replace(entry(twoArgs), `"read"`, `"check"`, 1), "thing.ps1", goodPS), "failsWhen"},
		"a change without changes":      {lib(strings.Replace(entry(twoArgs), `"read"`, `"change"`, 1), "thing.ps1", goodPS), "says what it changes"},
		"a dry run without WhatIf":      {lib(strings.Replace(entry(twoArgs+`, "changes": "a thing", "dryRun": true`), `"read"`, `"change"`, 1), "thing.ps1", goodPS), "go together"},
		"no help block":                 {lib(entry(twoArgs), "thing.ps1", strings.TrimPrefix(goodPS, "<#\n.SYNOPSIS\nDoes a thing.\n#>\n")), "help block"},
		"no Requires":                   {lib(entry(twoArgs), "thing.ps1", strings.Replace(goodPS, "#Requires -Version 5.1\n", "", 1)), "#Requires"},
		"no CmdletBinding":              {lib(entry(twoArgs), "thing.ps1", strings.Replace(goodPS, "[CmdletBinding()]\n", "", 1)), "CmdletBinding"},
		"errors that do not stop":       {lib(entry(twoArgs), "thing.ps1", strings.Replace(goodPS, "$ErrorActionPreference = 'Stop'\n", "", 1)), "ErrorActionPreference"},
		"a tab":                         {lib(entry(twoArgs), "thing.ps1", ps("\tWrite-Output 1")), "plain ASCII"},
		"a letter that is not ASCII":    {lib(entry(twoArgs), "thing.ps1", ps("Write-Output 'café'")), "plain ASCII"},
		"a carriage return":             {lib(entry(twoArgs), "thing.ps1", strings.ReplaceAll(goodPS, "\n", "\r\n")), "plain ASCII"},
		"trailing spaces":               {lib(entry(twoArgs), "thing.ps1", ps("Write-Output 1  ")), "ends in spaces"},
		"no final line break":           {lib(entry(twoArgs), "thing.ps1", strings.TrimSuffix(goodPS, "\n")), "exactly one line break"},
		"text run as code":              {lib(entry(twoArgs), "thing.ps1", ps("Invoke-Expression $Name")), "runs text as code"},
		"iex":                           {lib(entry(twoArgs), "thing.ps1", ps("$Name | iex")), "runs text as code"},
		"a download":                    {lib(entry(twoArgs), "thing.ps1", ps("(New-Object Net.WebClient).DownloadString($Name)")), "downloads files"},
		"an encoded command":            {lib(entry(twoArgs), "thing.ps1", ps("powershell -EncodedCommand $Name")), "hides what it runs"},
		"Defender turned off":           {lib(entry(twoArgs), "thing.ps1", ps("Set-MpPreference -DisableRealtimeMonitoring $true")), "Defender"},
		"the firewall turned off":       {lib(entry(twoArgs), "thing.ps1", ps("netsh advfirewall set allprofiles state off")), "firewall off"},
		"event logs cleared":            {lib(entry(twoArgs), "thing.ps1", ps("wevtutil cl System")), "clears event logs"},
		"a password as text":            {lib(entry(twoArgs), "thing.ps1", ps("ConvertTo-SecureString $Name -AsPlainText -Force")), "password as text"},
		"Wi-Fi passwords":               {lib(entry(twoArgs), "thing.ps1", ps("netsh wlan show profile name=$Name key=clear")), "Wi-Fi passwords"},
		"BitLocker passwords":           {lib(entry(twoArgs), "thing.ps1", ps("(Get-BitLockerVolume).KeyProtector.RecoveryPassword")), "BitLocker recovery passwords"},
		"BitLocker's own cmdlet":        {lib(entry(twoArgs), "thing.ps1", ps("Get-BitLockerVolume | Select-Object MountPoint, ProtectionStatus")), "BitLocker recovery passwords"},
		"the credential store dumped":   {lib(entry(twoArgs), "thing.ps1", ps(`rundll32.exe comsvcs.dll, MiniDump 612 C:\Windows\Temp\x.bin full`)), "stored credentials"},
		"its process dumped":            {lib(entry(twoArgs), "thing.ps1", ps("procdump.exe -ma lsass.exe $Name")), "stored credentials"},
		"its process only named":        {lib(entry(twoArgs), "thing.ps1", ps("$refused = @('lsass', 'csrss', 'wininit')")), ""},
		"a formatted disk":              {lib(entry(twoArgs), "thing.ps1", ps("Format-Volume -DriveLetter D")), "changes disks"},
		"Windows updates installed":     {lib(entry(twoArgs), "thing.ps1", ps("Install-WindowsUpdate -AcceptAll")), "patching engine"},
		"every product checked":         {lib(entry(twoArgs), "thing.ps1", ps("Get-CimInstance Win32_Product")), "Windows Installer"},
		"User Account Control changed":  {lib(entry(twoArgs), "thing.ps1", ps("Set-ItemProperty -Path $Name -Name EnableLUA -Value 0")), "User Account Control"},
		"User Account Control read":     {lib(entry(twoArgs), "thing.ps1", ps("(Get-ItemProperty -Path $Name).EnableLUA")), ""},
		"the update policy changed":     {lib(entry(twoArgs), "thing.ps1", ps(`reg add HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU /v NoAutoUpdate /d 1`)), "Windows Update policy"},
		"the update policy read":        {lib(entry(twoArgs), "thing.ps1", ps(`Get-ItemProperty -Path 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate'`)), ""},
		"a restart outside Power":       {lib(entry(twoArgs), "thing.ps1", ps("Restart-Computer -Force")), "restarts or shuts the computer down"},
		"a web request":                 {lib(strings.Replace(entry(twoArgs), "win.test.thing", "win.disk.thing", 1), "thing.ps1", ps("Invoke-WebRequest $Name")), "makes web requests"},
		"sh":                            {sh(`echo x`), ""},
		"a download piped to a shell":   {sh(`curl -s https://example.com/x | bash`), "pipes a download"},
		"eval":                          {sh(`eval "$1"`), "runs text as code"},
		"SELinux off":                   {sh(`setenforce 0`), "SELinux"},
		"the firewall stopped":          {sh(`systemctl stop firewalld`), "firewall or a protection"},
		"a password set":                {sh(`echo "root:x" | chpasswd`), "password"},
		"world-writable":                {sh(`chmod -R 777 /srv`), "writable by everyone"},
		"a new file system":             {sh(`mkfs.ext4 /dev/sdb1`), "changes disks"},
		"logs removed":                  {sh(`rm -f /var/log/auth.log`), "removes logs"},
		"the restart marker read":       {sh(`[ -f /var/run/reboot-required ] && echo needed`), ""},
		"a plain reboot":                {sh(`sleep 5; reboot`), "restarts or shuts the computer down"},
		"upgrades only listed":          {sh(`apt list --upgradable; dnf -q check-update; dnf updateinfo list`), ""},
		"every package upgraded":        {sh(`apt-get -y dist-upgrade`), "patching engine"},
		"a Linux restart outside Power": {sh(`systemctl reboot`), "restarts or shuts the computer down"},
		"unset variables allowed":       {fstest.MapFS{"library/linux/network/index.json": sh("x")["library/linux/network/index.json"], "library/linux/network/thing.sh": {Data: []byte("#!/usr/bin/env bash\n# Does a thing.\necho x\n")}}, "set -u"},
	}
	for name, c := range cases {
		_, err := load(c.fs, "library")
		switch {
		case c.want == "" && err != nil:
			t.Errorf("%s: refused: %v", name, err)
		case c.want != "" && (err == nil || !strings.Contains(err.Error(), c.want)):
			t.Errorf("%s: error %v, want one that says %q", name, err, c.want)
		}
	}
}

// A comment that names something refused is not a script that does it.
func TestCommentsAreNotCode(t *testing.T) {
	body := strings.Replace(goodPS, `Write-Output "$Name $Days"`, "# Never Invoke-Expression here.\nWrite-Output 1", 1)
	if _, err := load(lib(entry(twoArgs), "thing.ps1", body), "library"); err != nil {
		t.Errorf("a comment was read as code: %v", err)
	}
}

func TestDuplicateKeysAndNames(t *testing.T) {
	two := fstest.MapFS{
		"library/windows/network/index.json": {Data: []byte(entry(twoArgs))},
		"library/windows/network/thing.ps1":  {Data: []byte(goodPS)},
		"library/windows/security/index.json": {Data: []byte(strings.Replace(strings.Replace(entry(twoArgs), `"Network"`, `"Security"`, 1),
			`"Thing"`, `"Other"`, 1))},
		"library/windows/security/thing.ps1": {Data: []byte(goodPS)},
	}
	if _, err := load(two, "library"); err == nil || !strings.Contains(err.Error(), "the key") {
		t.Errorf("a key used twice: %v", err)
	}
	two["library/windows/security/index.json"] = &fstest.MapFile{Data: []byte(strings.Replace(strings.Replace(entry(twoArgs), `"Network"`, `"Security"`, 1),
		"win.test.thing", "win.test.other", 1))}
	if _, err := load(two, "library"); err == nil || !strings.Contains(err.Error(), "the name") {
		t.Errorf("a name used twice on one platform: %v", err)
	}
}

func TestKebab(t *testing.T) {
	for in, want := range map[string]string{"DryRun": "dry-run", "ThresholdPercent": "threshold-percent", "Days": "days"} {
		if got := kebab(in); got != want {
			t.Errorf("kebab(%q) = %q, want %q", in, got, want)
		}
	}
}

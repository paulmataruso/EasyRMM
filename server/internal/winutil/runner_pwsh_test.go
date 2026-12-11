package winutil

import (
	"encoding/base64"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The runner's logic, run by PowerShell 7 where the test finds pwsh, with the readers and writers that need Windows (the
// registry, services, optional features, the profile list) replaced by an in-memory computer. The Windows test
// (runner_windows_test.go) runs the real ones.

const runnerHarness = `$ErrorActionPreference = 'Stop'
. $args[0]
$script:Reg = @{}        # "keyname|name" -> @{ Type; Value }
$script:Svc = @{}
$script:Feat = @{}
$script:Appx = @{}
$script:Calls = New-Object System.Collections.ArrayList
$cfg = Get-Content -Raw -LiteralPath $args[1] | ConvertFrom-Json
foreach ($r in @($cfg.reg)) { if ($r) { $script:Reg[$r.k] = @{ Type = $r.t; Value = [string]$r.v } } }
foreach ($s in @($cfg.svc)) { if ($s) { $script:Svc[$s.n] = $s.v } }
foreach ($f in @($cfg.feat)) { if ($f) { $script:Feat[$f.n] = $f.v } }
foreach ($a in @($cfg.appx)) { if ($a) { $script:Appx[$a] = $true } }
$script:Fail = @($cfg.fail)

function Get-UserTargets {
    param([bool]$IncludeDefault)
    $t = @(
        @{ Scope = 'S-1-5-21-1-1-1-1001'; Root = 'HKEY_USERS\S-1-5-21-1-1-1-1001'; Dir = 'C:\Users\ann'; Kind = 'loaded' },
        @{ Scope = 'S-1-5-21-1-1-1-1002'; Root = $null; Dir = 'C:\Users\bob'; Kind = 'offline'; Hive = 'x' }
    )
    if ($IncludeDefault) { $t += @{ Scope = 'default'; Root = $null; Dir = 'C:\Users\Default'; Kind = 'default'; Hive = 'x' } }
    return $t
}
function Mount-UserHive {
    param($Target)
    if (-not $Target.Root) { $Target.Root = 'HKEY_USERS\EasyRMM_' + $Target.Scope + [string]$cfg.mountSuffix; $script:Calls.Add('mount ' + $Target.Scope) | Out-Null }
    return $true
}
function Dismount-UserHives { $script:Calls.Add('dismount') | Out-Null }
function Get-RegValue {
    param([string]$KeyName, [string]$Name)
    $e = $script:Reg["$KeyName|$Name"]
    if ($null -eq $e) { return @{ Exists = $false } }
    return @{ Exists = $true; Type = $e.Type; Value = $e.Value }
}
function Set-RegValue {
    param([string]$KeyName, [string]$Name, [string]$Type, [string]$Value)
    if ($script:Fail -contains $Name) { throw "access denied writing $Name" }
    $script:Reg["$KeyName|$Name"] = @{ Type = $Type; Value = $Value }
}
function Remove-RegValue { param([string]$KeyName, [string]$Name) $script:Reg.Remove("$KeyName|$Name") }
function Get-SvcStart { param([string]$Name) if ($script:Svc.ContainsKey($Name)) { return $script:Svc[$Name] } return $null }
function Set-SvcStart { param([string]$Name, [string]$Start) $script:Svc[$Name] = $Start }
function Get-FeatureState { param([string]$Name) if ($script:Feat.ContainsKey($Name)) { return $script:Feat[$Name] } return $null }
function Set-FeatureState { param([string]$Name, [bool]$Enable) $script:Feat[$Name] = $(if ($Enable) { 'Enabled' } else { 'Disabled' }); if ($Enable) { return (@($cfg.restartFeatures) -contains $Name) } }
function Test-AppxPresent { param([string]$Id) return $script:Appx.ContainsKey($Id) }
function Remove-AppxById { param([string]$Id) $script:Appx.Remove($Id) }
function Invoke-WuScript {
    param([string]$Text, $Target)
    $who = if ($Target) { $Target.Scope } else { 'machine' }
    $script:Calls.Add("script[$who] " + $Text.Trim().Split("` + "`n" + `")[0]) | Out-Null
}
function Invoke-WuFix { param([string]$Key, [bool]$Undo) $script:Calls.Add("fix $Key undo=$Undo") | Out-Null }
function Set-DnsState { param($Dns) $script:Calls.Add("dns reset=$($Dns.reset) $($Dns.primary)") | Out-Null }
function Test-DnsState { param($Dns) if ($script:DnsNow -eq $Dns.primary) { return 'on' } return 'off' }
function Complete-Explorer { $script:Calls.Add("explorer refresh=$script:ExplorerRefresh restart=$script:ExplorerRestart") | Out-Null }
$script:DnsNow = [string]$cfg.dnsNow

$exit = 0
try { Invoke-WinUtilRunner $args[2] } catch { $script:Calls.Add('threw: ' + $_.Exception.Message) | Out-Null; $exit = 9 }
$regOut = @{}
foreach ($k in $script:Reg.Keys) { $regOut[$k] = $script:Reg[$k].Value }
Write-Output ('STATE ' + (ConvertTo-Json -Depth 6 -Compress @{ reg = $regOut; svc = $script:Svc; feat = $script:Feat; appx = @($script:Appx.Keys); calls = @($script:Calls); exit = $exit }))
`

type fakeComputer struct {
	Reg  []fakeReg        `json:"reg"`
	Svc  []map[string]any `json:"svc"`
	Feat []map[string]any `json:"feat"`
	Appx []string         `json:"appx"`
	Fail []string         `json:"fail"`
	DNS  string           `json:"dnsNow"`
	// MountSuffix is added to the name an offline hive is loaded under, as the real runner loads each one under a new name.
	MountSuffix string `json:"mountSuffix"`
	// RestartFeatures are features that Windows enables only at its next restart.
	RestartFeatures []string `json:"restartFeatures"`
}

type fakeReg struct {
	K string `json:"k"`
	T string `json:"t"`
	V string `json:"v"`
}

type runnerOut struct {
	Out    string
	Result *result
	Lines  []string
	State  struct {
		Reg   map[string]string `json:"reg"`
		Svc   map[string]string `json:"svc"`
		Feat  map[string]string `json:"feat"`
		Appx  []string          `json:"appx"`
		Calls []string          `json:"calls"`
		Exit  int               `json:"exit"`
	}
}

// runRunner runs a request against the fake computer.
func runRunner(t *testing.T, comp fakeComputer, req *Request) runnerOut {
	t.Helper()
	pwsh, err := exec.LookPath("pwsh")
	if err != nil {
		t.Skip("PowerShell 7 (pwsh) is not installed")
	}
	dir := t.TempDir()
	raw, err := json.Marshal(req)
	if err != nil {
		t.Fatal(err)
	}
	cfg, _ := json.Marshal(comp)
	files := map[string]string{
		"runner.ps1": runnerScript, "harness.ps1": runnerHarness, "cfg.json": string(cfg),
	}
	for name, body := range files {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	b64 := base64.StdEncoding.EncodeToString(raw)
	out, err := exec.Command(pwsh, "-NoLogo", "-NoProfile", "-NonInteractive", "-File", filepath.Join(dir, "harness.ps1"),
		filepath.Join(dir, "runner.ps1"), filepath.Join(dir, "cfg.json"), b64).CombinedOutput()
	if err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	var ro runnerOut
	for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		line = strings.TrimRight(line, "\r")
		switch {
		case strings.HasPrefix(line, "STATE "):
			if err := json.Unmarshal([]byte(strings.TrimPrefix(line, "STATE ")), &ro.State); err != nil {
				t.Fatalf("%v: %s", err, line)
			}
		case strings.HasPrefix(line, ResultPrefix):
			r, err := parseResult(line)
			if err != nil {
				t.Fatalf("%v: %s", err, line)
			}
			ro.Result = r
		default:
			ro.Lines = append(ro.Lines, line)
		}
	}
	ro.Out = string(out)
	return ro
}

func (o runnerOut) item(t *testing.T, key string) resultItem {
	t.Helper()
	if o.Result == nil {
		t.Fatalf("no result line: %s", o.Out)
	}
	for _, it := range o.Result.Items {
		if it.Key == key {
			return it
		}
	}
	t.Fatalf("no result for %s in %+v", key, o.Result.Items)
	return resultItem{}
}

func (o runnerOut) called(sub string) bool {
	for _, c := range o.State.Calls {
		if strings.Contains(c, sub) {
			return true
		}
	}
	return false
}

const (
	annDark = `HKEY_USERS\S-1-5-21-1-1-1-1001\SOFTWARE\Microsoft\Windows\CurrentVersion\Themes\Personalize`
	bobDark = `HKEY_USERS\EasyRMM_S-1-5-21-1-1-1-1002\SOFTWARE\Microsoft\Windows\CurrentVersion\Themes\Personalize`
	defDark = `HKEY_USERS\EasyRMM_default\SOFTWARE\Microsoft\Windows\CurrentVersion\Themes\Personalize`
)

func TestRunnerAppliesPerUserAndUndoesWhatTheComputerHeld(t *testing.T) {
	c := mustLoad(t)
	comp := fakeComputer{Reg: []fakeReg{
		{annDark + "|AppsUseLightTheme", "DWord", "1"}, // the default: light
		{annDark + "|SystemUsesLightTheme", "DWord", "1"},
		{bobDark + "|AppsUseLightTheme", "DWord", "0"}, // bob already chose dark
	}}
	apply, err := c.BuildRequest(ActionApply, []Selection{{Key: "WPFToggleDarkMode"}}, false, false)
	if err != nil {
		t.Fatal(err)
	}
	o := runRunner(t, comp, apply)
	it := o.item(t, "WPFToggleDarkMode")
	if it.State != "on" || !o.Result.OK {
		t.Fatalf("apply: %+v", it)
	}
	// Each user's own hive, and the default profile's, was written; the computer's HKCU (the SYSTEM profile) was not.
	for _, k := range []string{annDark, bobDark, defDark} {
		if o.State.Reg[k+"|AppsUseLightTheme"] != "0" || o.State.Reg[k+"|SystemUsesLightTheme"] != "0" {
			t.Errorf("%s: %v", k, o.State.Reg)
		}
	}
	for k := range o.State.Reg {
		if strings.Contains(k, "HKEY_CURRENT_USER") || strings.HasPrefix(k, "HKEY_LOCAL_MACHINE") {
			t.Errorf("a per-user step wrote %s", k)
		}
	}
	if !o.called("mount S-1-5-21-1-1-1-1002") || !o.called("mount default") || !o.called("dismount") {
		t.Errorf("hives: %v", o.State.Calls)
	}
	if !o.called("explorer refresh=True") {
		t.Errorf("Explorer was not told: %v", o.State.Calls)
	}
	if len(it.Saved) == 0 || !strings.Contains(string(it.Saved), "S-1-5-21-1-1-1-1002") {
		t.Fatalf("what the computer held was not kept: %s", it.Saved)
	}

	// Undo gives each user back what the computer held, not upstream's default: bob had dark mode before.
	back := runRunner(t, fakeComputer{Reg: regsFrom(o.State.Reg)}, mustReq(t, c, ActionUndo, "WPFToggleDarkMode", it.Saved))
	bi := back.item(t, "WPFToggleDarkMode")
	if bi.State != "mixed" {
		t.Errorf("undo state %q: bob had dark mode before, so some of the parts still read as set: %+v", bi.State, bi)
	}
	if back.State.Reg[annDark+"|AppsUseLightTheme"] != "1" || back.State.Reg[bobDark+"|AppsUseLightTheme"] != "0" {
		t.Errorf("undo: %v", back.State.Reg)
	}
	if _, there := back.State.Reg[defDark+"|AppsUseLightTheme"]; there {
		t.Errorf("the default profile had no value before; undo removes it: %v", back.State.Reg)
	}

	// Without what was kept, undo writes upstream's original.
	plain := runRunner(t, fakeComputer{Reg: regsFrom(o.State.Reg)}, mustReq(t, c, ActionUndo, "WPFToggleDarkMode", nil))
	if plain.State.Reg[bobDark+"|AppsUseLightTheme"] != "1" {
		t.Errorf("undo without saved values: %v", plain.State.Reg)
	}
}

// An undo runs in a new process, which loads a profile's hive under a new name; what the apply saved as "no value" must still
// be matched and removed, not replaced by upstream's original (HideFileExt's is 1).
func TestRunnerUndoRemovesWhatWasAbsentInLoadedAndOfflineHives(t *testing.T) {
	c := mustLoad(t)
	const tail = `\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced|HideFileExt`
	ann := `HKEY_USERS\S-1-5-21-1-1-1-1001` + tail
	bobA := `HKEY_USERS\EasyRMM_S-1-5-21-1-1-1-1002-a` + tail
	defA := `HKEY_USERS\EasyRMM_default-a` + tail
	apply, err := c.BuildRequest(ActionApply, []Selection{{Key: "WPFToggleShowExt"}}, false, false)
	if err != nil {
		t.Fatal(err)
	}
	// ann (loaded) has no value, bob (offline) has 1, the Default profile has no value.
	o := runRunner(t, fakeComputer{MountSuffix: "-a", Reg: []fakeReg{{bobA, "DWord", "1"}}}, apply)
	it := o.item(t, "WPFToggleShowExt")
	for _, k := range []string{ann, bobA, defA} {
		if o.State.Reg[k] != "0" {
			t.Fatalf("apply did not write %s: %v", k, o.State.Reg)
		}
	}
	if !strings.Contains(string(it.Saved), `"x":false`) {
		t.Fatalf("the absent values were not kept: %s", it.Saved)
	}
	regs := []fakeReg{}
	for k, v := range o.State.Reg {
		regs = append(regs, fakeReg{strings.ReplaceAll(k, "-a"+tail, "-b"+tail), "DWord", v})
	}
	back := runRunner(t, fakeComputer{MountSuffix: "-b", Reg: regs}, mustReq(t, c, ActionUndo, "WPFToggleShowExt", it.Saved))
	bobB := `HKEY_USERS\EasyRMM_S-1-5-21-1-1-1-1002-b` + tail
	defB := `HKEY_USERS\EasyRMM_default-b` + tail
	if v, there := back.State.Reg[ann]; there {
		t.Errorf("loaded user: no value before, undo left %s", v)
	}
	if v, there := back.State.Reg[defB]; there {
		t.Errorf("Default profile: no value before, undo left %s", v)
	}
	if back.State.Reg[bobB] != "1" {
		t.Errorf("offline user held 1 before: %v", back.State.Reg)
	}
}

func regsFrom(m map[string]string) []fakeReg {
	var out []fakeReg
	for k, v := range m {
		out = append(out, fakeReg{K: k, T: "DWord", V: v})
	}
	return out
}

func mustReq(t *testing.T, c *Catalog, action, key string, saved json.RawMessage) *Request {
	t.Helper()
	r, err := c.BuildRequest(action, []Selection{{Key: key, Saved: saved}}, false, false)
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func TestRunnerMachineSettingsServicesAndCheck(t *testing.T) {
	c := mustLoad(t)
	comp := fakeComputer{
		Svc: []map[string]any{{"n": "DiagTrack", "v": "Automatic"}, {"n": "WerSvc", "v": "Manual"}},
		Reg: []fakeReg{{`HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control|SvcHostSplitThresholdInKB`, "DWord", "3670016"}},
	}
	// A check changes nothing and reads each part.
	chk := runRunner(t, comp, mustReq(t, c, ActionCheck, "WPFTweaksServices", nil))
	if st := chk.item(t, "WPFTweaksServices").State; st != "off" {
		t.Errorf("check before: %s", st)
	}
	if chk.State.Svc["DiagTrack"] != "Automatic" || chk.called("script") {
		t.Errorf("a check changed something: %+v", chk.State)
	}
	ap := runRunner(t, comp, mustReq(t, c, ActionApply, "WPFTweaksServices", nil))
	if st := ap.item(t, "WPFTweaksServices").State; st != "on" {
		t.Errorf("apply: %s %s", st, strings.Join(ap.Lines, "\n"))
	}
	if ap.State.Svc["DiagTrack"] != "Disabled" || ap.State.Svc["MapsBroker"] != "" {
		t.Errorf("services %v", ap.State.Svc)
	}
	// A service the computer does not have is left alone, and does not count against the item.
	if _, there := ap.State.Svc["CscService"]; there {
		t.Error("a missing service was made")
	}
	// Machine-wide items do not mount any user's hive.
	if ap.called("mount ") {
		t.Errorf("a machine item opened user hives: %v", ap.State.Calls)
	}
}

func TestRunnerFailureKeepsWhatWasChangedAndTheRest(t *testing.T) {
	c := mustLoad(t)
	comp := fakeComputer{Fail: []string{"HideFileExt"}}
	req, err := c.BuildRequest(ActionApply, []Selection{{Key: "WPFToggleShowExt"}, {Key: "WPFToggleHiddenFiles"}}, false, false)
	if err != nil {
		t.Fatal(err)
	}
	o := runRunner(t, comp, req)
	if o.Result.OK {
		t.Error("the result says ok with a failed item")
	}
	bad, good := o.item(t, "WPFToggleShowExt"), o.item(t, "WPFToggleHiddenFiles")
	if bad.State != "failed" || !strings.Contains(bad.Message, "access denied") {
		t.Errorf("failed item: %+v", bad)
	}
	if good.State != "on" {
		t.Errorf("the item after the failure: %+v", good)
	}
	if o.State.Exit != 0 {
		t.Errorf("a run where something worked is not a failed run (exit %d)", o.State.Exit)
	}
}

func TestRunnerRestorePointFailureStopsTheRun(t *testing.T) {
	c := mustLoad(t)
	req, err := c.BuildRequest(ActionApply, []Selection{{Key: "WPFToggleVerboseLogon"}}, true, false)
	if err != nil {
		t.Fatal(err)
	}
	o := runRunner(t, fakeComputer{Fail: []string{"SystemRestorePointCreationFrequency"}}, req)
	if o.Result != nil || o.State.Exit == 0 || !strings.Contains(o.Out, "Nothing was changed") {
		t.Errorf("a restore point that cannot be made must stop the run: %s", o.Out)
	}
	if len(o.State.Reg) != 0 {
		t.Errorf("something was changed: %v", o.State.Reg)
	}
	good := runRunner(t, fakeComputer{}, req)
	if good.item(t, "WPFToggleVerboseLogon").State != "on" {
		t.Errorf("with a restore point: %+v", good.Result)
	}
	if !good.called("script[machine] if (-not (Get-ComputerRestorePoint))") {
		t.Errorf("the restore point was not made: %v", good.State.Calls)
	}
}

// A feature that Windows enables only at its next restart brings no programs yet: the item's own steps (nfsadmin) are not run,
// the result says why, and without the restart they run in the same run.
func TestRunnerFeatureNeedingARestartDoesNotRunItsSteps(t *testing.T) {
	c := mustLoad(t)
	feats := []map[string]any{{"n": "ServicesForNFS-ClientOnly", "v": "Disabled"}, {"n": "ClientForNFS-Infrastructure", "v": "Disabled"}, {"n": "NFS-Administration", "v": "Disabled"}}
	now := runRunner(t, fakeComputer{Feat: feats}, mustReq(t, c, ActionApply, "WPFFeaturenfs", nil))
	if !now.called("script[machine] nfsadmin client stop") || now.item(t, "WPFFeaturenfs").Message != "" {
		t.Errorf("without a restart the steps run: %v %+v", now.State.Calls, now.item(t, "WPFFeaturenfs"))
	}
	later := runRunner(t, fakeComputer{Feat: feats, RestartFeatures: []string{"NFS-Administration"}}, mustReq(t, c, ActionApply, "WPFFeaturenfs", nil))
	it := later.item(t, "WPFFeaturenfs")
	if later.called("script[machine] nfsadmin") || !later.Result.OK {
		t.Errorf("the steps must wait for the restart: %v ok=%v", later.State.Calls, later.Result.OK)
	}
	if !strings.Contains(it.Message, "Windows must restart") || !strings.Contains(it.Message, "NFS-Administration") || strings.Contains(it.Message, "ClientForNFS") {
		t.Errorf("message: %q", it.Message)
	}
}

func TestRunnerFeaturesAppxAndDNS(t *testing.T) {
	c := mustLoad(t)
	comp := fakeComputer{
		Feat: []map[string]any{{"n": "Microsoft-Hyper-V-All", "v": "Disabled"}},
		Appx: []string{"Microsoft.GetHelp"}, DNS: "",
	}
	ap := runRunner(t, comp, mustReq(t, c, ActionApply, "WPFFeatureshyperv", nil))
	if ap.item(t, "WPFFeatureshyperv").State != "on" || ap.State.Feat["Microsoft-Hyper-V-All"] != "Enabled" {
		t.Errorf("feature: %+v %v", ap.item(t, "WPFFeatureshyperv"), ap.State.Feat)
	}
	un := runRunner(t, fakeComputer{Feat: []map[string]any{{"n": "Microsoft-Hyper-V-All", "v": "Enabled"}}}, mustReq(t, c, ActionUndo, "WPFFeatureshyperv", nil))
	if un.item(t, "WPFFeatureshyperv").State != "off" || un.State.Feat["Microsoft-Hyper-V-All"] != "Disabled" {
		t.Errorf("feature undo: %v", un.State.Feat)
	}
	var appx string
	for _, it := range c.Items {
		if it.Tab == TabDebloat && it.def.Appx[0] == "Microsoft.GetHelp" {
			appx = it.Key
		}
	}
	rm := runRunner(t, comp, mustReq(t, c, ActionApply, appx, nil))
	if rm.item(t, appx).State != "on" || len(rm.State.Appx) != 0 {
		t.Errorf("appx: %+v %v", rm.item(t, appx), rm.State.Appx)
	}
	dns, err := c.BuildRequest(ActionApply, []Selection{{Key: "WPFchangedns", Choice: "Quad9"}}, false, false)
	if err != nil {
		t.Fatal(err)
	}
	d := runRunner(t, fakeComputer{DNS: "9.9.9.9"}, dns)
	if !d.called("9.9.9.9") {
		t.Errorf("dns: %v", d.State.Calls)
	}
	chk := runRunner(t, fakeComputer{DNS: "9.9.9.9"}, mustReq(t, c, ActionCheck, "WPFchangedns", nil))
	var on []string
	for _, it := range chk.Result.Items {
		if it.State == "on" {
			on = append(on, it.Key)
		}
	}
	if len(on) != 1 || on[0] != "WPFchangedns#Quad9" {
		t.Errorf("dns check probes read on: %v", on)
	}
	fix := runRunner(t, comp, mustReq(t, c, ActionApply, "WPFFixesNTPPool", nil))
	if !fix.called("fix WPFFixesNTPPool undo=False") || fix.item(t, "WPFFixesNTPPool").State != "unknown" {
		t.Errorf("fix: %v %+v", fix.State.Calls, fix.item(t, "WPFFixesNTPPool"))
	}
	if msg := fix.item(t, "WPFFixesNTPPool").Message; !strings.Contains(msg, "nothing to read back") {
		t.Errorf("message %q", msg)
	}
}

func TestRunnerScriptStepsRunPerUserOnlyWhenTheyUseTheProfile(t *testing.T) {
	c := mustLoad(t)
	o := runRunner(t, fakeComputer{}, mustReq(t, c, ActionApply, "WPFTweaksDisableStoreSearch", nil))
	if !o.called("script[S-1-5-21-1-1-1-1001]") || !o.called("script[S-1-5-21-1-1-1-1002]") || !o.called("script[default]") || o.called("script[machine]") {
		t.Errorf("store search runs for each profile: %v", o.State.Calls)
	}
	m := runRunner(t, fakeComputer{}, mustReq(t, c, ActionApply, "WPFTweaksHiber", nil))
	if !m.called("script[machine]") || m.called("script[S-") {
		t.Errorf("powercfg runs once: %v", m.State.Calls)
	}
}

// The runner parses, and its pure helpers agree with the server's reading of values.
func TestRunnerHelpers(t *testing.T) {
	pwsh, err := exec.LookPath("pwsh")
	if err != nil {
		t.Skip("PowerShell 7 (pwsh) is not installed")
	}
	dir := t.TempDir()
	runner := filepath.Join(dir, "runner.ps1")
	test := filepath.Join(dir, "t.ps1")
	if err := os.WriteFile(runner, []byte(runnerScript), 0o600); err != nil {
		t.Fatal(err)
	}
	script := `$ErrorActionPreference = 'Stop'
. $args[0]
$o = @()
$o += ConvertTo-KeyName 'HKLM:\SOFTWARE\A' $null
$o += ConvertTo-KeyName 'HKCU:\Control Panel\Mouse' 'HKEY_USERS\S-1-5-21-9'
$o += ConvertTo-KeyName 'HKU:\.Default\Control Panel' $null
try { ConvertTo-KeyName 'HKCU:\x' $null } catch { $o += 'needs a user' }
try { ConvertTo-KeyName 'HKCR:\x' $null } catch { $o += 'unsupported' }
$o += Format-RegValue -1 'DWord'
$o += Format-RegValue 5 'DWord'
$o += Format-RegValue 'abc' 'String'
$o += Get-Verdict 0 0
$o += Get-Verdict 3 3
$o += Get-Verdict 3 0
$o += Get-Verdict 3 1
$o += (Split-KeyName 'HKEY_USERS\a\b')[1]
$o += (Get-List $null).Count
$o += (Get-List @('a','b')).Count
$o += [string](Test-UserPath 'hkcu:\x')
Write-Output (ConvertTo-Json -Compress @($o))
`
	if err := os.WriteFile(test, []byte(script), 0o600); err != nil {
		t.Fatal(err)
	}
	out, err := exec.Command(pwsh, "-NoLogo", "-NoProfile", "-NonInteractive", "-File", test, runner).CombinedOutput()
	if err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	var got []any
	if err := json.Unmarshal([]byte(strings.TrimSpace(string(out))), &got); err != nil {
		t.Fatalf("%v: %s", err, out)
	}
	want := []any{`HKEY_LOCAL_MACHINE\SOFTWARE\A`, `HKEY_USERS\S-1-5-21-9\Control Panel\Mouse`, `HKEY_USERS\.Default\Control Panel`,
		"needs a user", "unsupported", "4294967295", "5", "abc", "unknown", "on", "off", "mixed", `a\b`, float64(0), float64(2), "True"}
	if len(got) != len(want) {
		t.Fatalf("got %v", got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("[%d] = %v, want %v", i, got[i], want[i])
		}
	}
}

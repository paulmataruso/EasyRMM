//go:build windows

package firewall

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// run runs an action's pinned script in Windows PowerShell on stdin parameters, as the agent does, and decodes the result
// by the catalog's schema.
func run(t *testing.T, name, params string) *winmod.Result {
	t.Helper()
	return runScript(t, name, params)
}

// runScript runs a generated script (an action's, or change_control) the same way.
func runScript(t *testing.T, name, params string) *winmod.Result {
	t.Helper()
	// change_control is a native job's script, not a catalog action: its result is read by shape only.
	a := winmod.Action{Version: 1, Decode: func(d json.RawMessage) (json.RawMessage, error) { return d, nil }}
	if x, found := catalog(t).Lookup("windows_firewall." + name); found {
		a = x
	}
	file := filepath.Join(t.TempDir(), name+".ps1")
	if err := os.WriteFile(file, []byte(script(name)), 0o600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	cmd := exec.CommandContext(ctx, "powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", file)
	cmd.Env = windowsPowerShellEnv()
	cmd.Stdin = strings.NewReader(params)
	var out, errOut bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errOut
	if err := cmd.Run(); err != nil {
		t.Fatalf("%s failed: %v\nstdout: %s\nstderr: %s", name, err, out.String(), errOut.String())
	}
	res, err := a.ParseResult(out.String())
	if err != nil {
		t.Fatalf("%s: not a valid result: %v\n%s", name, err, out.String())
	}
	return res
}

// windowsPowerShellEnv is the test's environment with the PSModulePath of Windows PowerShell itself. A CI step runs in PowerShell 7,
// whose PSModulePath names PowerShell 7's module folders: Windows PowerShell inherits it and cannot load Microsoft.PowerShell.Security
// (Get-Acl, which the runner folder check uses). The agent gives a script its own PSModulePath the same way.
func windowsPowerShellEnv() []string {
	root := os.Getenv("SystemRoot")
	paths := filepath.Join(os.Getenv("ProgramFiles"), "WindowsPowerShell", "Modules") + ";" + filepath.Join(root, "System32", "WindowsPowerShell", "v1.0", "Modules")
	env := make([]string, 0, len(os.Environ())+1)
	for _, kv := range os.Environ() {
		if !strings.HasPrefix(strings.ToUpper(kv), "PSMODULEPATH=") {
			env = append(env, kv)
		}
	}
	return append(env, "PSModulePath="+paths)
}

// ps runs PowerShell text of the test's own (never a parameter) and returns what it printed.
func ps(t *testing.T, text string) string {
	t.Helper()
	cmd := exec.Command("powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", text)
	cmd.Env = windowsPowerShellEnv()
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("%s: %v\n%s", text, err, out)
	}
	return strings.TrimSpace(string(out))
}

func ok(t *testing.T, name, params string) json.RawMessage {
	t.Helper()
	res := run(t, name, params)
	if !res.OK {
		// What the computer holds of the change, for whoever reads the failure.
		held := ps(t, `$ErrorActionPreference = 'SilentlyContinue'
Get-ChildItem 'HKLM:\SOFTWARE\EasyRMM\Change\Ops' | ForEach-Object { 'record ' + $_.PSChildName + ' ' + (Get-ItemProperty $_.PSPath).entry }
Get-ScheduledTask -TaskName 'EasyRMM change revert *' | ForEach-Object { 'task ' + $_.TaskName + ' ' + $_.State + ' last result ' + (Get-ScheduledTaskInfo -TaskName $_.TaskName).LastTaskResult }
exit 0`)
		t.Fatalf("%s %s refused: %+v\n%s", name, params, res.Error, held)
	}
	return res.Data
}

func refused(t *testing.T, name, params, code string) {
	t.Helper()
	res := run(t, name, params)
	if res.OK {
		t.Fatalf("%s %s was not refused: %s", name, params, res.Data)
	}
	if res.Error.Code != code {
		t.Fatalf("%s %s: code %s (%s), want %s", name, params, res.Error.Code, res.Error.Message, code)
	}
}

// problem fails the test and says why in a log line (the runner's output keeps those).
func problem(t *testing.T, format string, args ...any) {
	t.Helper()
	t.Logf("PROBLEM: "+format, args...)
	t.Fail()
}

func getRule(t *testing.T, id string) Rule {
	t.Helper()
	var r RuleResult
	if err := json.Unmarshal(ok(t, "rule_get", `{"ruleId":"`+id+`"}`), &r); err != nil {
		t.Fatal(err)
	}
	return r.Rule
}

// TestRulesOnWindows runs the rule scripts on the runner (an administrator, as the agent's service is): a rule with every
// new field reads back, rules that share a display name are each changed by Name, a built-in rule is changed by Name,
// Core Networking is refused, and the folder reads refuse a share and a device path.
func TestRulesOnWindows(t *testing.T) {
	const tag = "EasyRMM-FW1-test"
	cleanup := func() {
		ps(t, `Get-NetFirewallRule -PolicyStore PersistentStore | Where-Object { $_.DisplayName -like '`+tag+`*' } | Remove-NetFirewallRule`)
	}
	cleanup()
	t.Cleanup(cleanup)
	defer func() { t.Logf("end of the rules test, failed=%v", t.Failed()) }()

	// Create with every field; read it back.
	ok(t, "rule_create", `{"displayName":"`+tag+` full","direction":"Inbound","action":"Allow","enabled":false,"description":"fw1","profile":"Domain,Private","protocol":"TCP","localPort":"8443","remotePort":"Any","program":"C:\\Windows\\System32\\svchost.exe","remoteAddress":"LocalSubnet","localAddress":"Any","service":"Spooler","interfaceType":"Wired,Wireless","edgeTraversalPolicy":"Block"}`)
	id := ps(t, `(Get-NetFirewallRule -DisplayName '`+tag+` full').Name`)
	r := getRule(t, id)
	if r.DisplayName != tag+" full" || r.Direction != "Inbound" || r.Enabled || r.Description != "fw1" || r.Protocol != "TCP" || r.LocalPort != "8443" ||
		r.Service != "Spooler" || r.InterfaceType != "Wired,Wireless" || r.Store != "Local" || !r.Editable || r.Owner != "easyrmm" {
		problem(t, "read back: %+v", r)
	}
	t.Logf("rule as read: %+v", r)
	if r.RemoteAddress != "LocalSubnet" {
		problem(t, "remote address %q", r.RemoteAddress)
	}

	// An ICMP rule with a type, and edge traversal.
	ok(t, "rule_create", `{"displayName":"`+tag+` icmp","direction":"Inbound","action":"Allow","enabled":false,"protocol":"ICMPv4","icmpType":"8","edgeTraversalPolicy":"Allow"}`)
	icmp := getRule(t, ps(t, `(Get-NetFirewallRule -DisplayName '`+tag+` icmp').Name`))
	if icmp.IcmpType != "8" || icmp.EdgeTraversalPolicy != "Allow" {
		problem(t, "icmp read back: %+v", icmp)
	}

	// A port keyword.
	ok(t, "rule_create", `{"displayName":"`+tag+` rpc","direction":"Inbound","action":"Allow","enabled":false,"protocol":"TCP","localPort":"RPCEPMap"}`)
	if rpc := getRule(t, ps(t, `(Get-NetFirewallRule -DisplayName '`+tag+` rpc').Name`)); rpc.LocalPort != "RPCEPMap" {
		problem(t, "keyword read back: %+v", rpc)
	}

	// Two rules with one display name: each is changed by its Name.
	ps(t, `New-NetFirewallRule -Name '`+tag+`-dup-a' -DisplayName '`+tag+` twin' -Group EasyRMM -Direction Inbound -Action Allow -Enabled False -Protocol TCP -LocalPort 9001 | Out-Null`)
	ps(t, `New-NetFirewallRule -Name '`+tag+`-dup-b' -DisplayName '`+tag+` twin' -Group EasyRMM -Direction Inbound -Action Allow -Enabled False -Protocol TCP -LocalPort 9002 | Out-Null`)
	refused(t, "rule_update", `{"displayName":"`+tag+` twin","description":"x"}`, "ambiguous")
	ok(t, "rule_update", `{"displayName":"`+tag+` twin","ruleId":"`+tag+`-dup-b","localPort":"9003","description":"b"}`)
	a, b := getRule(t, tag+"-dup-a"), getRule(t, tag+"-dup-b")
	if a.LocalPort != "9001" || a.Description != "" || b.LocalPort != "9003" || b.Description != "b" {
		problem(t, "twins: a=%+v b=%+v", a, b)
	}
	ok(t, "rule_enable", `{"displayName":"`+tag+` twin","ruleId":"`+tag+`-dup-a","enabled":true}`)
	if !getRule(t, tag+"-dup-a").Enabled || getRule(t, tag+"-dup-b").Enabled {
		t.Error("rule_enable changed the wrong twin")
	}
	ok(t, "rule_delete", `{"displayName":"`+tag+` twin","ruleId":"`+tag+`-dup-a"}`)
	if ps(t, `@(Get-NetFirewallRule -PolicyStore PersistentStore -DisplayName '`+tag+` twin' -ErrorAction SilentlyContinue).Count`) != "1" {
		t.Error("the delete by Name removed both twins or none")
	}
	refused(t, "rule_update", `{"displayName":"x","ruleId":"`+tag+`-nope","description":"x"}`, "not_found")

	// Clearing a field.
	ok(t, "rule_update", `{"displayName":"`+tag+` full","ruleId":"`+id+`","service":"Any","interfaceType":"Any"}`)
	if cleared := getRule(t, id); cleared.Service != "" || cleared.InterfaceType != "" {
		problem(t, "cleared: %+v", cleared)
	}

	// A built-in rule, by Name, is not EasyRMM's: the plain actions refuse it (the foreign actions change it, behind the revert).
	const builtin = "RemoteDesktop-UserMode-In-TCP"
	if ps(t, `@(Get-NetFirewallRule -PolicyStore PersistentStore -Name '`+builtin+`' -ErrorAction SilentlyContinue).Count`) == "1" {
		refused(t, "rule_update", `{"displayName":"Remote Desktop","ruleId":"`+builtin+`","enabled":false,"allowSessionCut":true}`, "foreign_change")
		refused(t, "rule_enable", `{"displayName":"Remote Desktop","ruleId":"`+builtin+`","enabled":false,"allowSessionCut":true}`, "foreign_change")
		refused(t, "rule_delete", `{"displayName":"Remote Desktop","ruleId":"`+builtin+`","allowSessionCut":true}`, "foreign_change")
		if r := getRule(t, builtin); !r.Editable || !r.ViaChange {
			problem(t, "a built-in rule is read as %+v", r)
		}
	} else {
		t.Logf("%s is not on this runner", builtin)
	}

	// Core Networking is read-only to edits.
	core := ps(t, `@(Get-NetFirewallRule -PolicyStore PersistentStore | Where-Object { $_.Name -like 'CoreNet-*' -and $_.Direction -eq 'Inbound' })[0].Name`)
	if core != "" {
		if cr := getRule(t, core); cr.Editable {
			problem(t, "a Core Networking rule is editable: %+v", cr)
		}
		refused(t, "rule_update", `{"displayName":"x","ruleId":"`+core+`","description":"x"}`, "core_networking")
		refused(t, "rule_delete", `{"displayName":"x","ruleId":"`+core+`"}`, "core_networking")
	}

	// An outbound rule EasyRMM did not add goes through the safe change as well.
	ps(t, `New-NetFirewallRule -Name '`+tag+`-out' -DisplayName '`+tag+` out' -Direction Outbound -Action Allow -Enabled False -Protocol TCP -RemotePort 9100 | Out-Null`)
	refused(t, "rule_update", `{"displayName":"x","ruleId":"`+tag+`-out","description":"x"}`, "foreign_change")

	// The list: the store of each rule, paging, and the filters.
	var all Rules
	if err := json.Unmarshal(ok(t, "rules", `{"search":"`+tag+`","limit":2}`), &all); err != nil {
		t.Fatal(err)
	}
	if all.Total < 5 || all.Returned != 2 || !all.Truncated {
		problem(t, "first page: %+v", all)
	}
	var next Rules
	if err := json.Unmarshal(ok(t, "rules", `{"search":"`+tag+`","limit":2,"offset":2}`), &next); err != nil {
		t.Fatal(err)
	}
	if next.Offset != 2 || next.Returned == 0 || next.Rules[0].Name == all.Rules[0].Name {
		problem(t, "second page: %+v", next)
	}
	var local Rules
	if err := json.Unmarshal(ok(t, "rules", `{"search":"`+tag+` full"}`), &local); err != nil || local.Total != 1 || local.Rules[0].Store != "Local" || local.Rules[0].Service != "" {
		problem(t, "a search: %v %+v", err, local)
	}
	var st Status
	if err := json.Unmarshal(ok(t, "status", `{}`), &st); err != nil || st.Rules.Total == 0 || st.Rules.Local == 0 {
		problem(t, "status: %v %+v", err, st)
	}
	t.Logf("status: %+v", st)
	// The whole list in pages stays under the size limit and keeps a stable order.
	seen := 0
	for off := 0; off < 100000; {
		var pg Rules
		if err := json.Unmarshal(ok(t, "rules", `{"offset":`+strconv.Itoa(off)+`}`), &pg); err != nil {
			t.Fatal(err)
		}
		seen += pg.Returned
		if !pg.Truncated || pg.Returned == 0 {
			if seen != pg.Total {
				problem(t, "the pages hold %d rules, the total is %d", seen, pg.Total)
			}
			break
		}
		off += pg.Returned
	}
}

// TestReadsOnWindows: the computer's installed programs, the executables of a folder, the folder browser and the choices.
func TestReadsOnWindows(t *testing.T) {
	var progs Programs
	if err := json.Unmarshal(ok(t, "programs", `{}`), &progs); err != nil || progs.Total == 0 {
		t.Fatalf("programs: %v %+v", err, progs)
	}
	t.Logf("%d programs, first %+v", progs.Total, progs.Programs[0])

	var files ProgramFiles
	if err := json.Unmarshal(ok(t, "program_files", `{"folder":"C:\\Windows\\System32\\WindowsPowerShell"}`), &files); err != nil || len(files.Files) == 0 {
		t.Fatalf("program files: %v %+v", err, files)
	}
	found := false
	for _, f := range files.Files {
		if strings.EqualFold(f.Name, "powershell.exe") {
			found = true
		}
	}
	if !found {
		problem(t, "powershell.exe is not listed: %+v", files)
	}
	refused(t, "program_files", `{"folder":"C:\\Windows\\NoSuchFolderFW1"}`, "not_found")
	refused(t, "program_files", `{"folder":"\\\\localhost\\C$"}`, "path_refused")

	var disks Browse
	if err := json.Unmarshal(ok(t, "browse", `{}`), &disks); err != nil || len(disks.Entries) == 0 || disks.Entries[0].Kind != "folder" {
		t.Fatalf("disks: %v %+v", err, disks)
	}
	var sys Browse
	if err := json.Unmarshal(ok(t, "browse", `{"path":"C:\\Windows\\System32"}`), &sys); err != nil || sys.Parent != `C:\Windows` {
		t.Fatalf("browse: %v %+v", err, sys)
	}
	for _, e := range sys.Entries {
		if e.Kind == "file" && !strings.HasSuffix(strings.ToLower(e.Name), ".exe") {
			problem(t, "a file that is not a program: %+v", e)
		}
	}
	for _, p := range []string{`\\\\localhost\\C$`, `\\\\?\\C:\\`, `\\\\.\\C:`, `C:\\Windows\\..\\Windows`} {
		refused(t, "browse", `{"path":"`+p+`"}`, "path_refused")
	}

	var ch Choices
	if err := json.Unmarshal(ok(t, "choices", `{}`), &ch); err != nil || len(ch.Services) == 0 {
		t.Fatalf("choices: %v", err)
	}
	t.Logf("%d services, %d adapters, rdp %v, ssh %v", len(ch.Services), len(ch.Adapters), ch.RDPPorts, ch.SSHPorts)
	// The Remote Desktop port is read from the computer, never assumed: one numeric port, whatever it is set to.
	if len(ch.RDPPorts) != 1 {
		t.Fatalf("rdp ports: %v", ch.RDPPorts)
	}
	for _, p := range append(slices.Clone(ch.RDPPorts), ch.SSHPorts...) {
		if n, err := strconv.Atoi(p); err != nil || n < 1 || n > 65535 {
			t.Errorf("port %q", p)
		}
	}
}

// TestForeignOnWindows arms real changes on the runner (Task Scheduler as SYSTEM): a foreign enable that nobody keeps is put back, an
// update and a delete that are put back by Revert now read back exactly, a keep makes the change stay and removes the task, a second
// change is refused, and the plain and the foreign actions refuse each other's rules.
func TestForeignOnWindows(t *testing.T) {
	const tag = "EasyRMM-FW1b-ci"
	reset := func() {
		ps(t, `$ErrorActionPreference = 'SilentlyContinue'
Get-NetFirewallRule -PolicyStore PersistentStore | Where-Object { $_.Name -like '`+tag+`*' } | ForEach-Object { Remove-NetFirewallRule -Name $_.Name }
Get-ScheduledTask -TaskName 'EasyRMM change revert *' -ErrorAction SilentlyContinue | ForEach-Object { Stop-ScheduledTask -TaskName $_.TaskName -ErrorAction SilentlyContinue; Unregister-ScheduledTask -TaskName $_.TaskName -Confirm:$false }
Start-Sleep -Seconds 1
Remove-Item 'HKLM:\SOFTWARE\EasyRMM\Change' -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item (Join-Path $env:ProgramFiles 'EasyRMM\Change') -Recurse -Force -ErrorAction SilentlyContinue
exit 0`)
	}
	reset()
	t.Cleanup(reset)
	dump := func(name string) string {
		return ps(t, `$r = Get-NetFirewallRule -PolicyStore PersistentStore -Name '`+name+`' -ErrorAction SilentlyContinue; if ($null -eq $r) { 'ABSENT' } else { $p = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $r; $a = Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $r; ('{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}|{8}' -f $r.DisplayName, $r.Enabled, $r.Action, $r.Direction, $r.Profile, $p.Protocol, ($p.LocalPort -join ','), ($a.RemoteAddress -join ','), $r.Description) }`)
	}
	state := func(op string) string {
		var r struct {
			State string `json:"state"`
		}
		res := runScript(t, "change_control", `{"verb":"status","opId":"`+op+`"}`)
		if !res.OK {
			t.Fatalf("status refused: %+v", res.Error)
		}
		if err := json.Unmarshal(res.Data, &r); err != nil {
			t.Fatal(err)
		}
		return r.State
	}
	waitState := func(op, want string) {
		for i := 0; i < 60; i++ {
			if state(op) == want {
				return
			}
			time.Sleep(2 * time.Second)
		}
		problem(t, "change %s is %s, want %s", op, state(op), want)
	}
	control := func(verb, op string) {
		res := runScript(t, "change_control", `{"verb":"`+verb+`","opId":"`+op+`"}`)
		if !res.OK {
			t.Fatalf("%s refused: %+v", verb, res.Error)
		}
	}
	ps(t, `New-NetFirewallRule -Name '`+tag+`-a' -DisplayName '`+tag+` a' -Description 'orig' -Direction Inbound -Action Allow -Enabled False -Protocol TCP -LocalPort 59999 -RemoteAddress LocalSubnet -Profile Domain,Private | Out-Null`)
	orig := dump(tag + "-a")

	refused(t, "rule_update", `{"displayName":"x","ruleId":"`+tag+`-a","description":"x"}`, "foreign_change")
	ps(t, `New-NetFirewallRule -Name '`+tag+`-own' -DisplayName '`+tag+` own' -Group EasyRMM -Direction Inbound -Action Allow -Enabled False | Out-Null`)
	refused(t, "foreign_enable", `{"displayName":"x","ruleId":"`+tag+`-own","enabled":true,"opId":"`+uuid.NewString()+`"}`, "not_foreign")

	// Not kept: put back by the task.
	op := uuid.NewString()
	ok(t, "foreign_enable", `{"displayName":"x","ruleId":"`+tag+`-a","enabled":true,"opId":"`+op+`","windowSeconds":45}`)
	waitState(op, "reverted")
	if got := dump(tag + "-a"); got != orig {
		problem(t, "after the revert: %s, want %s", got, orig)
	}

	// Update, then Revert now; delete, then Revert now.
	op = uuid.NewString()
	ok(t, "foreign_update", `{"displayName":"x","ruleId":"`+tag+`-a","newDisplayName":"`+tag+` renamed","protocol":"UDP","localPort":"59998","description":"changed","profile":"Public","opId":"`+op+`","windowSeconds":120}`)
	refused(t, "foreign_enable", `{"displayName":"x","ruleId":"`+tag+`-a","enabled":true,"opId":"`+uuid.NewString()+`"}`, "revert_pending")
	control("revert", op)
	waitState(op, "reverted")
	if got := dump(tag + "-a"); got != orig {
		problem(t, "after Revert now: %s, want %s", got, orig)
	}
	op = uuid.NewString()
	ok(t, "foreign_delete", `{"displayName":"x","ruleId":"`+tag+`-a","allowSessionCut":true,"opId":"`+op+`","windowSeconds":120}`)
	if dump(tag+"-a") != "ABSENT" {
		problem(t, "the rule is still there after the delete")
	}
	control("revert", op)
	waitState(op, "reverted")
	if got := dump(tag + "-a"); got != orig {
		problem(t, "after the delete was put back: %s, want %s", got, orig)
	}

	// Kept: the change stays and nothing of the revert is left.
	op = uuid.NewString()
	ok(t, "foreign_update", `{"displayName":"x","ruleId":"`+tag+`-a","description":"kept","opId":"`+op+`","windowSeconds":120}`)
	control("keep", op)
	if state(op) != "kept" || !strings.HasSuffix(dump(tag+"-a"), "|kept") {
		problem(t, "after the keep: %s %s", state(op), dump(tag+"-a"))
	}
	if n := ps(t, `@(Get-ScheduledTask -TaskName 'EasyRMM change revert *' -ErrorAction SilentlyContinue).Count`); n != "0" {
		problem(t, "%s revert tasks left after the keep", n)
	}
}

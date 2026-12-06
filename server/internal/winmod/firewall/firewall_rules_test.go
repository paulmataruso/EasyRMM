package firewall

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// FW1: a rule is named by its exact Name (ruleId), every field has its own parameter, and the port keywords the library
// needs are accepted where they belong.
func TestRulesV2Validate(t *testing.T) {
	cases := []struct {
		name, action, params string
		ok                   bool
	}{
		{"update by rule id", "windows_firewall.rule_update", `{"displayName":"Remote Desktop","ruleId":"RemoteDesktop-UserMode-In-TCP","enabled":false}`, true},
		{"update id wildcard", "windows_firewall.rule_update", `{"displayName":"x","ruleId":"Rule*","enabled":false}`, false},
		{"update id bracket", "windows_firewall.rule_update", `{"displayName":"x","ruleId":"[a]","enabled":false}`, false},
		{"update id alone changes nothing", "windows_firewall.rule_update", `{"displayName":"x","ruleId":"{1}"}`, false},
		{"update allowSessionCut alone changes nothing", "windows_firewall.rule_update", `{"displayName":"x","allowSessionCut":true}`, false},
		{"delete by rule id", "windows_firewall.rule_delete", `{"displayName":"Same name","ruleId":"{ABC}"}`, true},
		{"delete id wildcard", "windows_firewall.rule_delete", `{"displayName":"x","ruleId":"*"}`, false},
		{"enable", "windows_firewall.rule_enable", `{"displayName":"x","ruleId":"{1}","enabled":true}`, true},
		{"enable needs enabled", "windows_firewall.rule_enable", `{"displayName":"x"}`, false},
		{"get by id", "windows_firewall.rule_get", `{"ruleId":"{1}","store":"GroupPolicy"}`, true},
		{"get by name", "windows_firewall.rule_get", `{"displayName":"x"}`, true},
		{"get nothing", "windows_firewall.rule_get", `{}`, false},
		{"get store without id", "windows_firewall.rule_get", `{"displayName":"x","store":"Local"}`, false},
		{"get bad store", "windows_firewall.rule_get", `{"ruleId":"x","store":"Registry"}`, false},
		{"rpc keyword", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","protocol":"TCP","localPort":"RPC"}`, true},
		{"rpcepmap keyword", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","protocol":"TCP","localPort":"RPCEPMap"}`, true},
		{"rpc keyword outbound", "windows_firewall.rule_create", `{"displayName":"x","direction":"Outbound","action":"Allow","protocol":"TCP","localPort":"RPC"}`, false},
		{"rpc keyword udp", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","protocol":"UDP","localPort":"RPC"}`, false},
		{"rpc keyword remote", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","protocol":"TCP","remotePort":"RPC"}`, false},
		{"keyword mixed with a port", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","protocol":"TCP","localPort":"RPC,80"}`, false},
		{"teredo", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","protocol":"UDP","localPort":"Teredo"}`, true},
		{"iphttps out", "windows_firewall.rule_create", `{"displayName":"x","direction":"Outbound","action":"Allow","protocol":"TCP","remotePort":"IPHTTPSOut"}`, true},
		{"unknown keyword", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","protocol":"TCP","localPort":"Foo"}`, false},
		{"update keyword keeps rule protocol", "windows_firewall.rule_update", `{"displayName":"x","localPort":"RPC"}`, true},
		{"every new field", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","protocol":"ICMPv4","icmpType":"8,0:0","localAddress":"10.0.0.1","service":"Spooler","interfaceType":"Wired,Wireless","interfaceAlias":"Ethernet,Wi-Fi 2","edgeTraversalPolicy":"DeferToUser"}`, true},
		{"icmp type without icmp", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","protocol":"TCP","icmpType":"8"}`, false},
		{"icmp type bad", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","protocol":"ICMPv4","icmpType":"8;calc"}`, false},
		{"edge traversal outbound", "windows_firewall.rule_create", `{"displayName":"x","direction":"Outbound","action":"Allow","edgeTraversalPolicy":"Allow"}`, false},
		{"bad edge value", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","edgeTraversalPolicy":"Always"}`, false},
		{"service wildcard", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","service":"*"}`, false},
		{"interface alias wildcard", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","interfaceAlias":"Eth*"}`, false},
		{"interface type bad", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","interfaceType":"Satellite"}`, false},
		{"protocol gre", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","protocol":"47"}`, true},
		{"protocol too big", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","protocol":"300"}`, false},
		{"rules offset", "windows_firewall.rules", `{"offset":200,"limit":100}`, true},
		{"rules negative offset", "windows_firewall.rules", `{"offset":-1}`, false},
		{"choices", "windows_firewall.choices", `{}`, true},
		{"programs", "windows_firewall.programs", `{"limit":100,"offset":0}`, true},
		{"program files", "windows_firewall.program_files", `{"folder":"C:\\Program Files\\App"}`, true},
		{"program files unc", "windows_firewall.program_files", `{"folder":"\\\\server\\share"}`, false},
		{"program files device", "windows_firewall.program_files", `{"folder":"\\\\?\\C:\\"}`, false},
		{"program files dotdot", "windows_firewall.program_files", `{"folder":"C:\\a\\..\\Windows"}`, false},
		{"program files needs folder", "windows_firewall.program_files", `{}`, false},
		{"browse disks", "windows_firewall.browse", `{}`, true},
		{"browse folder", "windows_firewall.browse", `{"path":"C:\\Program Files"}`, true},
		{"browse unc", "windows_firewall.browse", `{"path":"\\\\server\\share"}`, false},
		{"browse device", "windows_firewall.browse", `{"path":"\\\\.\\C:"}`, false},
		{"browse dotdot", "windows_firewall.browse", `{"path":"C:\\..\\Windows"}`, false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := action(t, tc.action).Validate(json.RawMessage(tc.params))
			if (err == nil) != tc.ok {
				t.Errorf("Validate(%s) = %v, want ok=%v", tc.params, err, tc.ok)
			}
		})
	}
}

func TestNewActionsAreReadsOrConfirmedWrites(t *testing.T) {
	for _, n := range []string{"choices", "programs", "program_files", "browse"} {
		a := action(t, "windows_firewall."+n)
		if !a.IsPlainRead() || a.Changes {
			t.Errorf("%s is not a plain read", n)
		}
	}
	for _, n := range []string{"choices", "programs"} {
		if action(t, "windows_firewall."+n).Freshness == 0 {
			t.Errorf("%s is not a snapshot", n)
		}
	}
	e := action(t, "windows_firewall.rule_enable")
	if !e.Changes || !e.NeedsConfirm() || e.Subject != "displayName" || string(e.Permission) != "device.configure" {
		t.Errorf("rule_enable: %+v", e)
	}
}

// IP-HTTPS out is port 443 to the server: a Block of it for every program cuts the agents like a block of 443 does.
func TestIPHTTPSOutBlockCutsTheAgent(t *testing.T) {
	withServer(t)
	err := action(t, "windows_firewall.rule_create").Check(create(map[string]any{"protocol": "TCP", "remotePort": "IPHTTPSOut"}))
	if e, ok := apperr.As(err); !ok || e.Code != CodeWouldCutAgent {
		t.Errorf("a block of IPHTTPSOut: %v", err)
	}
}

func TestParseNewResults(t *testing.T) {
	ok := func(name, data string) {
		t.Helper()
		out := winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data + `,"error":null}`
		if r, err := action(t, name).ParseResult(out); err != nil || !r.OK {
			t.Fatalf("%s: %v %+v", name, err, r)
		}
	}
	ok("windows_firewall.choices", `{"services":[{"name":"Spooler","displayName":"Print Spooler","path":"C:\\Windows\\System32\\spoolsv.exe"}],"adapters":[{"name":"Ethernet","description":"Intel","status":"Up"}],"rdpPorts":["3390"],"sshPorts":[],"truncated":false}`)
	ok("windows_firewall.programs", `{"total":1,"returned":1,"truncated":false,"offset":0,"programs":[{"name":"App","publisher":"","version":"1","installLocation":"C:\\App","executable":"C:\\App\\app.exe"}]}`)
	ok("windows_firewall.program_files", `{"folder":"C:\\App","truncated":false,"files":[{"name":"app.exe","path":"C:\\App\\app.exe","size":10}]}`)
	ok("windows_firewall.browse", `{"path":"","parent":"","truncated":false,"entries":[{"name":"C:\\","path":"C:\\","kind":"folder","size":0}]}`)
	ok("windows_firewall.rule_enable", `{"summary":"done","name":"x","ruleId":"{1}"}`)
	rule := `{"name":"{1}","displayName":"x","description":"","group":"","direction":"Inbound","action":"Allow","enabled":true,"profile":"Any","protocol":"ICMPv4","localPort":"Any","remotePort":"Any","program":"Any","remoteAddress":"Any","store":"GroupPolicy","gpo":"Default","owner":"policy","editable":false,"why":"Set by Group Policy.","localAddress":"10.0.0.1","service":"Spooler","interfaceType":"Wired","interfaceAlias":"Ethernet","icmpType":"8","edgeTraversalPolicy":"Allow"}`
	ok("windows_firewall.rule_get", `{"rule":`+rule+`}`)
	ok("windows_firewall.rules", `{"total":300,"returned":1,"truncated":true,"offset":10,"rules":[`+rule+`]}`)
}

// The scripts keep the rules' guards: the rules a write may not touch, the two refusals of the agent guard, and the
// exact-Name lookup in the local store.
func TestWriteScriptsGuards(t *testing.T) {
	for _, n := range []string{"rule_update", "rule_delete", "rule_enable"} {
		s := action(t, "windows_firewall."+n).Script
		for _, want := range []string{"Find-WriteRule", "Assert-Writable", "-PolicyStore PersistentStore -Name", "managed_by_policy", "core_networking", "foreign_outbound", "session_open"} {
			if !strings.Contains(s, want) {
				t.Errorf("%s lacks %q", n, want)
			}
		}
	}
	for _, n := range []string{"rule_update", "rule_delete"} {
		if !strings.Contains(action(t, "windows_firewall."+n).Script, "agent_guard_rule") {
			t.Errorf("%s lost the agent-guard rule refusal", n)
		}
	}
	for _, n := range []string{"rule_update", "rule_enable"} {
		if !strings.Contains(action(t, "windows_firewall."+n).Script, "would_cut_agent") {
			t.Errorf("%s lost the would_cut_agent check", n)
		}
	}
	// One variant of each shared helper, not two.
	for _, a := range Actions() {
		if c := strings.Count(a.Script, "function Get-AgentPeers"); c > 1 {
			t.Errorf("%s defines Get-AgentPeers %d times", a.Name, c)
		}
		if c := strings.Count(a.Script, "function ConvertTo-RuleDto"); c > 1 {
			t.Errorf("%s defines ConvertTo-RuleDto %d times", a.Name, c)
		}
	}
}

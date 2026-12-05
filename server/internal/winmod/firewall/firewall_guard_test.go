package firewall

import (
	"context"
	"os"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/agentreach"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

func withServer(t *testing.T) {
	t.Helper()
	old := agentreach.Lookup
	agentreach.Lookup = func(context.Context, string) ([]string, error) { return []string{"203.0.113.10"}, nil }
	SetServerEndpoints([]agentreach.Endpoint{{Host: "rmm.example.com", Port: 443}, {Host: "mesh.example.com", Port: 4443}})
	t.Cleanup(func() {
		agentreach.Lookup = old
		SetServerEndpoints(nil)
	})
}

func create(extra map[string]any) map[string]any {
	p := map[string]any{"displayName": "Test", "direction": "Outbound", "action": "Block"}
	for k, v := range extra {
		p[k] = v
	}
	return p
}

// A new outbound Block rule that matches the agents' connection to the server is refused: Windows applies a Block rule
// before any Allow rule, so nothing could make up for it.
func TestRuleCreateRefusesABlockOfTheAgent(t *testing.T) {
	withServer(t)
	cut := map[string]map[string]any{
		"every program, every port":      create(nil),
		"every program, 443":             create(map[string]any{"protocol": "TCP", "remotePort": "443"}),
		"a range with 443":               create(map[string]any{"protocol": "TCP", "remotePort": "400-500"}),
		"the mesh port":                  create(map[string]any{"protocol": "TCP", "remotePort": "4443"}),
		"the server's address":           create(map[string]any{"remoteAddress": "203.0.113.10"}),
		"the server's subnet, 443":       create(map[string]any{"protocol": "TCP", "remotePort": "443", "remoteAddress": "203.0.113.0/24"}),
		"a keyword that holds it":        create(map[string]any{"protocol": "TCP", "remotePort": "443", "remoteAddress": "Internet"}),
		"the agent program":              create(map[string]any{"program": `C:\Program Files\EasyRMM\easyrmm-agent.exe`}),
		"meshagent":                      create(map[string]any{"program": `C:\Program Files\EasyRMM Mesh\MeshAgent.exe`, "protocol": "TCP", "remotePort": "4443"}),
		"the patch agent":                create(map[string]any{"program": `%ProgramFiles%\EasyPatch Agent\EasyPatch.Agent.exe`}),
		"name lookups for every program": create(map[string]any{"protocol": "UDP", "remotePort": "53"}),
		"name lookups over tcp":          create(map[string]any{"protocol": "TCP", "remotePort": "53,853"}),
	}
	for name, params := range cut {
		err := action(t, "windows_firewall.rule_create").Check(params)
		if e, ok := apperr.As(err); !ok || e.Code != CodeWouldCutAgent || !strings.Contains(e.Message, "EasyRMM") {
			t.Errorf("%s: %v", name, err)
		}
	}
	fine := map[string]map[string]any{
		"another program":          create(map[string]any{"program": `C:\Program Files\App\app.exe`}),
		"another network, 443":     create(map[string]any{"protocol": "TCP", "remotePort": "443", "remoteAddress": "198.51.100.0/24"}),
		"port 80":                  create(map[string]any{"protocol": "TCP", "remotePort": "80"}),
		"udp 443 (QUIC)":           create(map[string]any{"protocol": "UDP", "remotePort": "443"}),
		"icmp":                     create(map[string]any{"protocol": "ICMPv4"}),
		"disabled":                 create(map[string]any{"enabled": false}),
		"an allow":                 {"displayName": "Test", "direction": "Outbound", "action": "Allow"},
		"inbound":                  {"displayName": "Test", "direction": "Inbound", "action": "Block"},
		"dns of one address":       create(map[string]any{"protocol": "UDP", "remotePort": "53", "remoteAddress": "198.51.100.9"}),
		"another program's dns":    create(map[string]any{"program": `C:\Program Files\App\app.exe`, "protocol": "UDP", "remotePort": "53"}),
		"the agent to another net": create(map[string]any{"program": `C:\Program Files\EasyRMM\easyrmm-agent.exe`, "protocol": "TCP", "remotePort": "443", "remoteAddress": "198.51.100.0/24"}),
	}
	for name, params := range fine {
		if err := action(t, "windows_firewall.rule_create").Check(params); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestRuleCreateWithoutKnownServersOnlyChecksPorts(t *testing.T) {
	SetServerEndpoints(nil)
	if err := action(t, "windows_firewall.rule_create").Check(create(map[string]any{"protocol": "TCP", "remotePort": "80"})); err != nil {
		t.Errorf("%v", err)
	}
	if err := action(t, "windows_firewall.rule_create").Check(create(map[string]any{"protocol": "UDP", "remotePort": "53"})); err == nil {
		t.Error("name lookups need no server address")
	}
}

func TestIsAgentProgram(t *testing.T) {
	for p, want := range map[string]bool{
		`C:\Program Files\EasyRMM\easyrmm-agent.exe`: true, `C:\X\MESHAGENT.EXE`: true, `%ProgramFiles%\P\EasyPatch.Agent.exe`: true,
		`C:\App\agent.exe`: false, `C:\easyrmm-agent.exe.bak`: false, "": false,
	} {
		if isAgentProgram(p) != want {
			t.Errorf("%q", p)
		}
	}
}

// The script is what stops a profile from blocking outbound traffic, because only the computer knows where the agent
// programs are. These checks keep its parts in place; the Windows runs of the release prove them.
func TestProfileSetScriptGuardsOutboundBlock(t *testing.T) {
	s := action(t, "windows_firewall.profile_set").Script
	for _, want := range []string{
		"'EasyRMM-AgentGuard'", "Get-AgentPrograms", "easyrmm-agent.exe", "agent_not_found", "would_cut_agent",
		"agent_unreachable", "Get-NetFirewallApplicationFilter", "$before",
	} {
		if !strings.Contains(s, want) {
			t.Errorf("profile_set.ps1 lacks %q", want)
		}
	}
	// The allow rules come before the profile changes.
	if strings.Index(s, "Set-GuardRule ('EasyRMM-AgentGuard-'") > strings.Index(s, "Set-NetFirewallProfile -Name $name @splat") {
		t.Error("the allow rules must be made before the profile is changed")
	}
	for _, name := range []string{"rule_delete", "rule_update"} {
		b, err := os.ReadFile("scripts/" + name + ".ps1")
		if err != nil || !strings.Contains(string(b), "agent_guard_rule") {
			t.Errorf("%s.ps1 does not protect the agent guard rules", name)
		}
	}
	u, _ := os.ReadFile("scripts/rule_update.ps1")
	if !strings.Contains(string(u), "would_cut_agent") {
		t.Error("rule_update.ps1 does not refuse an outbound Block rule that matches the agents")
	}
}

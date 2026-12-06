package host

import (
	"strings"
	"testing"
)

func TestCollectorServiceIsTheAgentsProgramUnderItsOwnVirtualAccount(t *testing.T) {
	p := Paths{Root: t.TempDir(), OS: "windows"}
	s := p.CollectorService(`C:\spool`)
	if s.Name != "easyrmm-collect" || s.Account != `NT SERVICE\easyrmm-collect` || s.Binary != p.Binary() {
		t.Errorf("%+v", s)
	}
	if got := strings.Join(s.Args, " "); got != `collect --windows-service --spool C:\spool` {
		t.Errorf("arguments: %s", got)
	}
	if s.RecoveryCommand != "" || s.RestartDelay <= 0 {
		t.Errorf("a plain restart on failure was expected: %+v", s)
	}
	// The agent's own service stays LocalSystem.
	if a := p.AgentService(); a.Account != "" {
		t.Errorf("the agent's account: %q", a.Account)
	}
}

package jobkeyapi

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
)

func TestTrustKeyCommandIsForThePlatformAndForcesOnlyWhenNeeded(t *testing.T) {
	v := jobkeys.RepinView{Generation: 3, Key: "AAAA"}
	if got := trustKeyCommand("linux", v); got != "sudo easyrmm-agent trust-key 3:AAAA" {
		t.Errorf("linux: %q", got)
	}
	v.Force = true
	if got := trustKeyCommand("linux", v); got != "sudo easyrmm-agent trust-key 3:AAAA --force" {
		t.Errorf("linux, forced: %q", got)
	}
	want := `& "$env:ProgramFiles\EasyRMM\Agent\easyrmm-agent.exe" trust-key 3:AAAA --force`
	if got := trustKeyCommand("windows", v); got != want {
		t.Errorf("windows: %q", got)
	}
}

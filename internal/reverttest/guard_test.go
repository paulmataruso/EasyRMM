package reverttest

import (
	"os"
	"os/exec"
	"strings"
	"testing"
)

// A firewall tool without a stand-in must fail, never reach the real one on the machine that runs the tests.
func TestRealFirewallToolsAreDeniedWithoutAStandIn(t *testing.T) {
	e := New(t)
	out, _ := e.RunWith("/bin/sh", "iptables-legacy-restore </dev/null; echo rc=$?")
	if !strings.Contains(out, "reverttest: the real iptables-legacy-restore") || !strings.Contains(out, "rc=99") {
		t.Errorf("a tool with no stand-in was not denied: %q", out)
	}
	// The ones that have a stand-in run the stand-in (it logs the call), restore included.
	e.RunWith("/bin/sh", "echo '*filter' | iptables-restore; echo '*filter' | ip6tables-restore")
	calls := strings.Join(e.Calls(), "\n")
	if !strings.Contains(calls, "iptables-restore") || !strings.Contains(calls, "ip6tables-restore") {
		t.Errorf("the restore stand-ins were not used: %s", calls)
	}
}

// The namespace guard tells the host's own namespace from a private one.
func TestPrivateNetnsGuard(t *testing.T) {
	host, err := os.Readlink("/proc/1/ns/net")
	if err != nil {
		t.Skip("no /proc")
	}
	if got := netnsOf(t); got != host {
		t.Skipf("this test does not run in the host's namespace (%s)", got)
	}
	if os.Geteuid() != 0 {
		t.Skip("needs root to make a namespace")
	}
	if _, err := exec.LookPath("unshare"); err != nil {
		t.Skip("needs unshare")
	}
	if got := netnsOf(t, "unshare", "-n"); got == host {
		t.Errorf("a new namespace reads as the host's: %s", got)
	}
	AssertPrivateNetns(t, "unshare", "-n") // passes
}

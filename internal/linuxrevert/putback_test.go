package linuxrevert_test

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/reverttest"
)

// A change that takes rules away saves what it took, and the revert puts it back (the firewall policy's undo).

func TestFirewalldRevertPutsBackWhatTheChangeRemoved(t *testing.T) {
	e := reverttest.New(t)
	e.SetState("fwd/running", "")
	e.SetState("fwd/public.run", "")
	e.SetState("fwd/public.perm", "port=22/tcp\n")
	arm(t, e, op1, "fw-firewalld")
	// The change removed the port (runtime) and says so.
	e.Run("rv_record " + op1 + " fwd.readd 'public\tport\t22/tcp'")
	if out, code := e.Fire(op1); code != 0 {
		t.Fatalf("fire exited %d:\n%s", code, out)
	}
	if got := e.StateFile("fwd/public.run"); !strings.Contains(got, "port=22/tcp") {
		t.Errorf("the removed port was not put back: %q", got)
	}
	if e.OpState(op1) != "reverted" {
		t.Errorf("state %q", e.OpState(op1))
	}
}

func TestIptablesRevertRestoresTheSavedRuleset(t *testing.T) {
	e := reverttest.New(t)
	arm(t, e, op1, "fw-ipt")
	e.Run("printf '*filter\\n-A INPUT -j ACCEPT\\nCOMMIT\\n' >" + e.Base + "/" + op1 + "/runtime/ipt.save.iptables")
	if out, code := e.Fire(op1); code != 0 {
		t.Fatalf("fire exited %d:\n%s", code, out)
	}
	found := false
	for _, c := range e.Calls() {
		if strings.HasPrefix(c, "iptables-restore") || strings.Contains(c, "restore") {
			found = true
		}
	}
	if !found {
		t.Errorf("iptables-restore was not run; calls: %v", e.Calls())
	}
}

func TestUfwRevertReloadsWhenAskedTo(t *testing.T) {
	e := reverttest.New(t)
	arm(t, e, op1, "fw-ufw")
	e.Run("rv_put " + op1 + " ufw.reload 1")
	if out, code := e.Fire(op1); code != 0 {
		t.Fatalf("fire exited %d:\n%s", code, out)
	}
	found := false
	for _, c := range e.Calls() {
		if c == "ufw reload" {
			found = true
		}
	}
	if !found {
		t.Errorf("ufw was not reloaded; calls: %v", e.Calls())
	}
}

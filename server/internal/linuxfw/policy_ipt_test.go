package linuxfw

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/google/uuid"
)

// iptablesLab is a lab whose firewall is legacy iptables (the host's iptables-legacy, in the namespace).
func iptablesLab(t *testing.T) *nsLab {
	t.Helper()
	needTools(t, "iptables-legacy", "ip6tables-legacy", "iptables-legacy-save")
	l := newLab(t)
	for _, n := range []string{"iptables", "ip6tables", "iptables-save", "ip6tables-save", "iptables-restore", "ip6tables-restore"} {
		target, err := exec.LookPath(strings.Replace(n, "tables", "tables-legacy", 1))
		if err != nil {
			t.Skip("needs " + n + "-legacy")
		}
		_ = os.Remove(filepath.Join(l.env.Bin, n))
		if err := os.Symlink(target, filepath.Join(l.env.Bin, n)); err != nil {
			t.Fatal(err)
		}
	}
	root := filepath.Join(l.env.Root, "root")
	if err := os.MkdirAll(filepath.Join(root, "etc", "iptables"), 0o755); err != nil {
		t.Fatal(err)
	}
	l.env.Extra = append(l.env.Extra, "EASYRMM_FW_ROOT="+root)
	// An iptables firewall holds at least one rule, or EasyRMM would call the computer's firewall nftables.
	l.hostCmd("iptables", "-A", "INPUT", "-i", "lo", "-j", "ACCEPT")
	if !strings.Contains(l.hostCmd("iptables", "-S"), "-A INPUT") {
		t.Skip("legacy iptables does not work in a namespace here")
	}
	return l
}

func (l *nsLab) hostCmd(args ...string) string {
	l.t.Helper()
	path, err := exec.LookPath(strings.Replace(args[0], "tables", "tables-legacy", 1))
	if err != nil {
		l.t.Skip("needs " + args[0] + "-legacy")
	}
	return sh(l.t, append([]string{"ip", "netns", "exec", l.host, path}, args[1:]...)...)
}

func TestPolicyScriptIptables(t *testing.T) {
	l := iptablesLab(t)
	l.listen(22, 8080)
	if !l.reach(8080) {
		t.Fatal("8080 is not reachable before the policy")
	}
	before := l.hostCmd("iptables", "-S")
	op := uuid.NewString()
	words := l.wordsBase(op, "p-allow=tcp|22|any|", "p-allow=tcp|9000-9100|custom|203.0.113.0/24")
	prev := l.result(append([]string{ActionPolicyPreview}, words...)...)
	if prev.Backend != "iptables" || strings.Contains(string(prev.Policy), `"refusals":[{`) {
		t.Fatalf("preview: backend %s\n%s", prev.Backend, prev.Policy)
	}
	if l.hostCmd("iptables", "-S") != before {
		t.Fatal("the preview changed the firewall")
	}
	r := l.result(append([]string{ActionPolicyApply}, words...)...)
	if !r.OK || r.Change == nil || r.Change.State != "armed" {
		t.Fatalf("apply: %+v", r)
	}
	if !l.reach(22) {
		t.Error("SSH is cut off")
	}
	if l.reach(8080) {
		t.Error("8080 is still reachable")
	}
	rules := l.hostCmd("iptables", "-S", "INPUT")
	lines := strings.Split(strings.TrimSpace(rules), "\n")
	if last := lines[len(lines)-1]; !strings.Contains(last, "-j DROP") {
		t.Errorf("the last rule is not a drop: %q", last)
	}
	if !strings.Contains(rules, "-A INPUT -i lo -j ACCEPT") {
		t.Errorf("the rule that was there before is gone:\n%s", rules)
	}
	if data, err := os.ReadFile(filepath.Join(l.env.Root, "root", "etc", "iptables", "rules.v4")); err == nil {
		t.Errorf("an un-kept policy leaked to disk:\n%s", data)
	}
	// A second policy is refused until the first is taken away.
	if a := l.result(append([]string{ActionPolicyApply}, l.wordsBase(uuid.NewString(), "p-allow=tcp|22|any|")...)...); a.OK {
		t.Errorf("a second apply answered %+v", a)
	}
	l.fire(op)
	if !l.reach(8080) {
		t.Error("8080 is still blocked after the revert")
	}
	if after := l.hostCmd("iptables", "-S"); after != before {
		t.Errorf("the revert did not put the rules back:\n%s\nwant\n%s", after, before)
	}
}

func TestPolicyScriptIptablesUndo(t *testing.T) {
	l := iptablesLab(t)
	l.listen(22, 8080)
	op := uuid.NewString()
	if r := l.result(append([]string{ActionPolicyApply}, l.wordsBase(op, "p-allow=tcp|22|any|")...)...); !r.OK {
		t.Fatalf("apply: %+v", r)
	}
	if r := l.result(ActionPolicyKeep, "p-op="+op); !r.OK || r.Change == nil || r.Change.State != "kept" {
		t.Fatalf("keep: %+v", r)
	}
	if data, err := os.ReadFile(filepath.Join(l.env.Root, "root", "etc", "iptables", "rules.v4")); err != nil || !strings.Contains(string(data), "easyrmm:policy:") {
		t.Fatalf("the kept policy is not on disk: %v\n%s", err, data)
	}
	withPolicy := l.hostCmd("iptables", "-S")
	undo := uuid.NewString()
	if r := l.result(ActionPolicyUndo, "p-op="+undo, "p-window=120"); !r.OK {
		t.Fatalf("undo: %+v", r)
	}
	if !l.reach(8080) {
		t.Error("8080 is still blocked after the undo")
	}
	// An undo that is not kept puts the policy back exactly as it was.
	l.fire(undo)
	if after := l.hostCmd("iptables", "-S"); after != withPolicy {
		t.Errorf("the revert did not restore the rules:\n%s\nwant\n%s", after, withPolicy)
	}
	if l.reach(8080) {
		t.Error("the revert of the undo did not put the policy back")
	}
	if !l.reach(22) {
		t.Error("SSH is cut after the revert of the undo")
	}
	if l.env.OpState(undo) != "reverted" {
		t.Errorf("the undo's state is %q", l.env.OpState(undo))
	}
}

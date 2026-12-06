package linuxrevert_test

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/reverttest"
)

const tag1 = "easyrmm:policy:11111111"

func fire(t *testing.T, e *reverttest.Env, op, want string) {
	t.Helper()
	out, code := e.Fire(op)
	if got := e.OpState(op); got != want {
		t.Fatalf("state %q, want %q (exit %d):\n%s\nresult: %s", got, want, code, out, e.Read(filepath.Join(e.Base, op, "result")))
	}
}

func TestKindNft(t *testing.T) {
	saved := "table inet easyrmm_fw {\n\tchain input {\n\t\ttype filter hook input priority 0; policy drop;\n\t\ttcp dport 22 accept\n\t}\n}\n"
	t.Run("a table that was there goes back", func(t *testing.T) {
		e := reverttest.New(t)
		e.SetState("nft/table", saved)
		file := e.Write("firewall.nft", "old file\n")
		arm(t, e, op1, "fw-nft", file)
		e.SetState("nft/table", "table inet easyrmm_fw {\n\tchain input {\n\t\tpolicy drop;\n\t}\n}\n")
		e.Write("firewall.nft", "new file\n")
		fire(t, e, op1, "reverted")
		if got := e.StateFile("nft/table"); got != saved {
			t.Errorf("table:\n%s", got)
		}
		if got := e.Read(file); got != "old file\n" {
			t.Errorf("file %q", got)
		}
	})
	t.Run("a table EasyRMM added is deleted", func(t *testing.T) {
		e := reverttest.New(t)
		file := filepath.Join(e.Files, "firewall.nft") // absent when armed
		arm(t, e, op1, "fw-nft", file)
		e.SetState("nft/table", saved)
		e.Write("firewall.nft", "persisted too early\n")
		fire(t, e, op1, "reverted")
		if e.Exists(filepath.Join(e.State, "nft", "table")) {
			t.Error("the table is still there")
		}
		if e.Exists(file) {
			t.Error("the file the change wrote is still there (an un-kept change must never persist)")
		}
	})
	t.Run("other tables are not touched", func(t *testing.T) {
		e := reverttest.New(t)
		e.SetState("nft/chain.inet.filter.input", "1|tcp dport 22 accept\n")
		arm(t, e, op1, "fw-nft")
		fire(t, e, op1, "reverted")
		if got := e.StateFile("nft/chain.inet.filter.input"); got != "1|tcp dport 22 accept\n" {
			t.Errorf("another table changed: %q", got)
		}
	})
}

func TestKindIptables(t *testing.T) {
	e := reverttest.New(t)
	e.SetState("ipt/iptables", "*filter\n:INPUT ACCEPT [0:0]\n-A INPUT -p tcp --dport 22 -j ACCEPT\nCOMMIT\n")
	v6 := e.Write("rules.v6", "# v6 as it was\n")
	v4 := e.Write("rules.v4", "# v4 as it was\n")
	arm(t, e, op1, "fw-ipt", v4, v6)
	mine := "INPUT -m comment --comment " + tag1 + " -j DROP"
	script := `iptables -A ` + mine + `; ip6tables -A ` + mine + `
iptables -A INPUT -p tcp --dport 8080 -j ACCEPT
rv_record ` + op1 + ` ipt.policy 'iptables filter INPUT ACCEPT'
iptables -P INPUT DROP
iptables -N EASYRMM; rv_record ` + op1 + ` ipt.chains 'iptables filter EASYRMM'`
	if out, code := e.Run(script); code != 0 {
		t.Fatalf("%s", out)
	}
	// The v4 file leaked the un-kept rules to disk; the v6 file was not touched by the change.
	e.Write("rules.v4", "-A INPUT -m comment --comment "+tag1+" -j DROP\n")
	e.Write("rules.v6", "# v6 edited by somebody else\n")
	fire(t, e, op1, "reverted")
	got := e.StateFile("ipt/iptables")
	if strings.Contains(got, tag1) || strings.Contains(got, "EASYRMM") || !strings.Contains(got, ":INPUT ACCEPT") {
		t.Errorf("iptables:\n%s", got)
	}
	if !strings.Contains(got, "--dport 22 -j ACCEPT") || !strings.Contains(got, "--dport 8080 -j ACCEPT") {
		t.Errorf("a rule that is not the change's was removed:\n%s", got)
	}
	if got := e.StateFile("ipt/ip6tables"); strings.Contains(got, tag1) {
		t.Errorf("ip6tables:\n%s", got)
	}
	if got := e.Read(v4); got != "# v4 as it was\n" {
		t.Errorf("a leaked persistence file was not restored: %q", got)
	}
	if got := e.Read(v6); got != "# v6 edited by somebody else\n" {
		t.Errorf("a persistence file without the tag was overwritten: %q", got)
	}
}

func TestKindUfw(t *testing.T) {
	e := reverttest.New(t)
	e.SetState("ufw/rules", "22/tcp ALLOW IN Anywhere\n")
	e.SetState("ufw/active", "no\n")
	arm(t, e, op1, "fw-ufw")
	e.SetState("ufw/rules", "22/tcp ALLOW IN Anywhere\n443/tcp ALLOW IN Anywhere # easyrmm-policy-11111111\n80/tcp ALLOW IN Anywhere # easyrmm-policy-11111111\n8080/tcp ALLOW IN Anywhere # other\n")
	e.SetState("ufw/default", "deny\n")
	e.SetState("ufw/active", "yes\n")
	fire(t, e, op1, "reverted")
	if got := e.StateFile("ufw/rules"); got != "22/tcp ALLOW IN Anywhere\n8080/tcp ALLOW IN Anywhere # other\n" {
		t.Errorf("rules:\n%s", got)
	}
	if got := strings.TrimSpace(e.StateFile("ufw/active")); got != "no" {
		t.Errorf("active %q: ufw was off before", got)
	}
}

func TestKindUfwDefaultAndActive(t *testing.T) {
	e := reverttest.New(t)
	e.SetState("ufw/default", "allow\n")
	arm(t, e, op1, "fw-ufw")
	e.SetState("ufw/default", "deny\n")
	fire(t, e, op1, "reverted")
	if got := strings.TrimSpace(e.StateFile("ufw/default")); got != "allow" {
		t.Errorf("default %q", got)
	}
	if got := strings.TrimSpace(e.StateFile("ufw/active")); got != "yes" {
		t.Errorf("active %q: ufw was on before", got)
	}
}

func TestKindFirewalld(t *testing.T) {
	e := reverttest.New(t)
	e.SetState("fwd/running", "")
	e.SetState("fwd/public.run", "service=ssh\n")
	e.SetState("fwd/public.perm", "service=ssh\n")
	e.SetState("fwd/internal.target", "ACCEPT\n")
	arm(t, e, op1, "fw-firewalld")
	script := `rv_record ` + op1 + ` fwd.add 'public	service	https'
rv_record ` + op1 + ` fwd.add '-	port	8443/tcp'
rv_record ` + op1 + ` fwd.add 'internal	source	10.0.0.0/8'
rv_record ` + op1 + ` fwd.target 'internal	ACCEPT'
firewall-cmd --add-service=https; firewall-cmd --permanent --add-service=https
firewall-cmd --add-port=8443/tcp; firewall-cmd --permanent --add-port=8443/tcp
firewall-cmd --zone=internal --add-source=10.0.0.0/8; firewall-cmd --permanent --zone=internal --add-source=10.0.0.0/8
firewall-cmd --permanent --zone=internal --set-target=DROP`
	if out, code := e.Run(script); code != 0 {
		t.Fatal(out)
	}
	fire(t, e, op1, "reverted")
	for _, f := range []string{"fwd/public.run", "fwd/public.perm"} {
		if got := e.StateFile(f); got != "service=ssh\n" {
			t.Errorf("%s:\n%s", f, got)
		}
	}
	for _, f := range []string{"fwd/internal.run", "fwd/internal.perm"} {
		if got := strings.TrimSpace(e.StateFile(f)); got != "" {
			t.Errorf("%s:\n%s", f, got)
		}
	}
	if got := strings.TrimSpace(e.StateFile("fwd/internal.target")); got != "ACCEPT" {
		t.Errorf("target %q", got)
	}
	if !strings.Contains(e.StateFile("calls.log"), "firewall-cmd --reload") {
		t.Error("no reload after a changed target")
	}
}

func TestKindFirewalldNotRunningUsesOffline(t *testing.T) {
	e := reverttest.New(t)
	arm(t, e, op1, "fw-firewalld")
	e.Run("rv_record " + op1 + " fwd.add 'public\tservice\thttps'")
	fire(t, e, op1, "reverted")
	if !strings.Contains(e.StateFile("calls.log"), "firewall-offline-cmd") && e.Exists(filepath.Join(e.Bin, "firewall-offline-cmd")) {
		t.Error("the offline command was not used")
	}
}

func TestKindRuleNft(t *testing.T) {
	setup := func(t *testing.T) *reverttest.Env {
		e := reverttest.New(t)
		e.SetState("nft/chain.inet.filter.input", "1|tcp dport 22 accept\n2|tcp dport 80 accept\n3|counter drop\n")
		arm(t, e, op1, "fw-rule")
		script := `rv_put ` + op1 + ` rule.engine nft; rv_put ` + op1 + ` rule.fam inet; rv_put ` + op1 + ` rule.table filter
rv_put ` + op1 + ` rule.chain input; rv_put ` + op1 + ` rule.saved 'tcp dport 80 accept'; rv_put ` + op1 + ` rule.prev 'tcp dport 22 accept'`
		if out, code := e.Run(script); code != 0 {
			t.Fatal(out)
		}
		return e
	}
	t.Run("replace", func(t *testing.T) {
		e := setup(t)
		e.Run("rv_put " + op1 + " rule.op replace; rv_put " + op1 + " rule.current 'tcp dport 8080 accept'")
		e.SetState("nft/chain.inet.filter.input", "1|tcp dport 22 accept\n2|tcp dport 8080 accept\n3|counter drop\n")
		fire(t, e, op1, "reverted")
		if got := e.StateFile("nft/chain.inet.filter.input"); got != "1|tcp dport 22 accept\n2|tcp dport 80 accept\n3|counter drop\n" {
			t.Errorf("chain:\n%s", got)
		}
	})
	t.Run("remove goes back after its neighbour", func(t *testing.T) {
		e := setup(t)
		e.Run("rv_put " + op1 + " rule.op remove")
		e.SetState("nft/chain.inet.filter.input", "1|tcp dport 22 accept\n3|counter drop\n")
		fire(t, e, op1, "reverted")
		if got := e.StateFile("nft/chain.inet.filter.input"); got != "1|tcp dport 22 accept\n4|tcp dport 80 accept\n3|counter drop\n" {
			t.Errorf("chain:\n%s", got)
		}
	})
	t.Run("remove of the first rule goes back first", func(t *testing.T) {
		e := setup(t)
		e.Run("rv_put " + op1 + " rule.op remove; rv_put " + op1 + " rule.prev ''; rv_put " + op1 + " rule.saved 'tcp dport 22 accept'")
		e.SetState("nft/chain.inet.filter.input", "2|tcp dport 80 accept\n3|counter drop\n")
		fire(t, e, op1, "reverted")
		if got := e.StateFile("nft/chain.inet.filter.input"); !strings.HasPrefix(got, "4|tcp dport 22 accept\n2|") {
			t.Errorf("chain:\n%s", got)
		}
	})
	t.Run("a rule that is still there is left alone", func(t *testing.T) {
		e := setup(t)
		e.Run("rv_put " + op1 + " rule.op replace; rv_put " + op1 + " rule.current 'tcp dport 8080 accept'")
		fire(t, e, op1, "reverted")
		if got := e.StateFile("nft/chain.inet.filter.input"); got != "1|tcp dport 22 accept\n2|tcp dport 80 accept\n3|counter drop\n" {
			t.Errorf("chain:\n%s", got)
		}
	})
	t.Run("a rule that cannot be put back fails the revert", func(t *testing.T) {
		e := setup(t)
		e.Run("rv_put " + op1 + " rule.op replace; rv_put " + op1 + " rule.current 'tcp dport 8080 accept'")
		e.SetState("nft/chain.inet.filter.input", "")
		if err := os.Remove(filepath.Join(e.State, "nft", "chain.inet.filter.input")); err != nil {
			t.Fatal(err)
		}
		fire(t, e, op1, "revert_failed")
	})
}

func TestKindRuleIptables(t *testing.T) {
	rules := "*filter\n:INPUT ACCEPT [0:0]\n-A INPUT -p tcp --dport 22 -j ACCEPT\n-A INPUT -p tcp --dport 80 -j ACCEPT\n-A INPUT -j DROP\nCOMMIT\n"
	setup := func(t *testing.T) *reverttest.Env {
		e := reverttest.New(t)
		e.SetState("ipt/iptables", rules)
		arm(t, e, op1, "fw-rule")
		script := `rv_put ` + op1 + ` rule.engine ipt; rv_put ` + op1 + ` rule.cmd iptables; rv_put ` + op1 + ` rule.table filter
rv_put ` + op1 + ` rule.chain INPUT; rv_put ` + op1 + ` rule.pos 2; rv_put ` + op1 + ` rule.saved '-A INPUT -p tcp --dport 80 -j ACCEPT'`
		if out, code := e.Run(script); code != 0 {
			t.Fatal(out)
		}
		return e
	}
	t.Run("replace", func(t *testing.T) {
		e := setup(t)
		e.Run("rv_put " + op1 + " rule.op replace; rv_put " + op1 + " rule.current '-A INPUT -p tcp --dport 8080 -j ACCEPT'")
		e.SetState("ipt/iptables", strings.Replace(rules, "--dport 80 ", "--dport 8080 ", 1))
		fire(t, e, op1, "reverted")
		if got := e.StateFile("ipt/iptables"); got != rules {
			t.Errorf("rules:\n%s", got)
		}
	})
	t.Run("remove", func(t *testing.T) {
		e := setup(t)
		e.Run("rv_put " + op1 + " rule.op remove")
		e.SetState("ipt/iptables", strings.Replace(rules, "-A INPUT -p tcp --dport 80 -j ACCEPT\n", "", 1))
		fire(t, e, op1, "reverted")
		if got := e.StateFile("ipt/iptables"); got != rules {
			t.Errorf("rules:\n%s", got)
		}
	})
}

func sshdSetup(t *testing.T, env ...string) *reverttest.Env {
	t.Helper()
	e := reverttest.New(t)
	e.Extra = env
	e.Write("sshd_config", "Port 22\nPermitRootLogin no\n")
	e.SetState("ssh/listening", "22\n")
	e.SetState("units/ssh.service", "")
	e.SetState("active/ssh.service", "")
	return e
}

func TestKindSshdRestoresAReachablePort(t *testing.T) {
	e := sshdSetup(t)
	drop := e.Write("sshd_config.d/50-easyrmm.conf", "Port 2222\n")
	_ = drop
	// Armed with the main file and a drop-in that does not exist yet.
	dropIn := filepath.Join(e.Files, "sshd_config.d", "60-easyrmm.conf")
	if err := os.Remove(drop); err != nil {
		t.Fatal(err)
	}
	arm(t, e, op1, "sshd", e.SSHDConfig, dropIn)
	// The change moves sshd to port 2222 and reloads: port 22 is closed.
	e.Write("sshd_config", "Port 2222\nPermitRootLogin no\n")
	e.Write("sshd_config.d/60-easyrmm.conf", "Port 2222\n")
	if out, code := e.Run("systemctl reload ssh.service"); code != 0 {
		t.Fatal(out)
	}
	if got := e.StateFile("ssh/listening"); got != "2222\n" {
		t.Fatalf("the stand-in's change did not move the port: %q", got)
	}
	fire(t, e, op1, "reverted")
	if got := e.Read(e.SSHDConfig); got != "Port 22\nPermitRootLogin no\n" {
		t.Errorf("sshd_config %q", got)
	}
	if e.Exists(dropIn) {
		t.Error("the drop-in the change added is still there")
	}
	if got := e.StateFile("ssh/listening"); got != "22\n" {
		t.Errorf("sshd does not listen on 22 again: %q", got)
	}
	if !strings.Contains(e.StateFile("calls.log"), "systemctl reload ssh.service") {
		t.Error("sshd was not reloaded")
	}
}

func TestKindSshdSocketActivated(t *testing.T) {
	e := sshdSetup(t)
	e.SetState("active/ssh.socket", "")
	arm(t, e, op1, "sshd", e.SSHDConfig)
	e.Write("sshd_config", "Port 2222\n")
	fire(t, e, op1, "reverted")
	if !strings.Contains(e.StateFile("calls.log"), "systemctl restart ssh.socket") {
		t.Errorf("ssh.socket was not restarted after the ports changed:\n%s", e.StateFile("calls.log"))
	}
}

func TestKindSshdNoSocketRestartWhenPortsSame(t *testing.T) {
	e := sshdSetup(t)
	e.SetState("active/ssh.socket", "")
	arm(t, e, op1, "sshd", e.SSHDConfig)
	e.Write("sshd_config", "Port 22\nPermitRootLogin yes\n")
	fire(t, e, op1, "reverted")
	if strings.Contains(e.StateFile("calls.log"), "restart ssh.socket") {
		t.Error("ssh.socket was restarted though the ports did not change")
	}
}

func TestKindSshdSELinux(t *testing.T) {
	e := sshdSetup(t, "RT_SELINUX=1")
	arm(t, e, op1, "sshd", e.SSHDConfig)
	e.Run("rv_record " + op1 + " ssh.semanage 2222")
	e.Write("sshd_config", "Port 2222\n")
	fire(t, e, op1, "reverted")
	calls := e.StateFile("calls.log")
	if !strings.Contains(calls, "semanage port -d -t ssh_port_t -p tcp 2222") {
		t.Errorf("the port was not taken out of SELinux:\n%s", calls)
	}
	if !strings.Contains(calls, "restorecon -F "+e.SSHDConfig) {
		t.Errorf("labels were not restored:\n%s", calls)
	}
}

func TestKindSshdFailuresAreReported(t *testing.T) {
	t.Run("sshd does not reload", func(t *testing.T) {
		e := sshdSetup(t)
		arm(t, e, op1, "sshd", e.SSHDConfig)
		e.Write("sshd_config", "Port 2222\n")
		e.Extra = []string{"RT_RELOAD_FAIL=1"}
		fire(t, e, op1, "revert_failed")
		if res := e.Read(filepath.Join(e.Base, op1, "result")); !strings.Contains(res, "did not reload") {
			t.Errorf("result %q", res)
		}
	})
	t.Run("nothing answers on the port", func(t *testing.T) {
		e := sshdSetup(t)
		arm(t, e, op1, "sshd", e.SSHDConfig)
		e.Write("sshd_config", "Port 2222\n")
		e.SetState("ssh/listening", "2222\n")
		// The service is not active, so nothing reloads and nothing listens on 22 again.
		if err := os.Remove(filepath.Join(e.State, "active", "ssh.service")); err != nil {
			t.Fatal(err)
		}
		fire(t, e, op1, "revert_failed")
		if res := e.Read(filepath.Join(e.Base, op1, "result")); !strings.Contains(res, "banner on port 22") {
			t.Errorf("result %q", res)
		}
	})
	t.Run("a configuration sshd rejects", func(t *testing.T) {
		e := sshdSetup(t)
		e.Write("sshd_config", "INVALID\n")
		arm(t, e, op1, "sshd", e.SSHDConfig)
		fire(t, e, op1, "revert_failed")
		if res := e.Read(filepath.Join(e.Base, op1, "result")); !strings.Contains(res, "sshd -t") {
			t.Errorf("result %q", res)
		}
	})
}

// A change that is still armed after a restart is reverted by the timer's
// next run: running the revert twice, as a boot after the deadline does, is safe.
func TestRevertAfterRebootIsIdempotent(t *testing.T) {
	e := sshdSetup(t)
	arm(t, e, op1, "sshd", e.SSHDConfig)
	e.Write("sshd_config", "Port 2222\n")
	// The machine restarted mid-revert: the record says reverting.
	e.Write(filepath.Join(e.Base, op1, "state"), "reverting\n")
	fire(t, e, op1, "reverted")
	fire(t, e, op1, "reverted")
	if got := e.Read(e.SSHDConfig); got != "Port 22\nPermitRootLogin no\n" {
		t.Errorf("sshd_config %q", got)
	}
}

func TestRevertOfAnArmingThatNeverFinished(t *testing.T) {
	e := reverttest.New(t)
	arm(t, e, op1, "sshd", e.Write("conf", "x"))
	e.Write(filepath.Join(e.Base, op1, "state"), "arming\n")
	e.Write("conf", "changed\n")
	if _, code := e.Fire(op1); code != 0 {
		t.Fatal("exit", code)
	}
	if got := e.Read(filepath.Join(e.Files, "conf")); got != "changed\n" {
		t.Errorf("an arming that never finished changed a file: %q", got)
	}
	if e.Exists(filepath.Join(e.Base, "current")) {
		t.Error("current is left")
	}
}

// The files of ufw and firewalld go back with the change, and the running firewall reads them again.
func TestKindRuleFilesEngines(t *testing.T) {
	for _, c := range []struct {
		engine, file, reload string
	}{
		{"ufw", "user.rules", "ufw reload"},
		{"fwd", "public.xml", "firewall-cmd --reload"},
	} {
		t.Run(c.engine, func(t *testing.T) {
			e := reverttest.New(t)
			e.SetState("ufw/active", "yes\n")
			e.SetState("fwd/running", "")
			file := e.Write(c.file, "saved rules\n")
			arm(t, e, op1, "fw-rule", file)
			e.Run("rv_put " + op1 + " rule.engine " + c.engine + "; rv_put " + op1 + " rule.op replace")
			e.Write(c.file, "changed rules\n")
			fire(t, e, op1, "reverted")
			if got := e.Read(file); got != "saved rules\n" {
				t.Errorf("the file: %q", got)
			}
			if !strings.Contains(e.StateFile("calls.log"), c.reload) {
				t.Errorf("the firewall was not told to read its files again:\n%s", e.StateFile("calls.log"))
			}
		})
	}
}

// A prune puts back our table as it was and each iptables rule it took out, in their old order.
func TestKindPrune(t *testing.T) {
	saved := "table inet easyrmm_fw {\n\tchain input {\n\t\ttype filter hook input priority -10; policy accept;\n\t\ttcp dport 8443 accept comment \"easyrmm:0123456789ab\"\n\t}\n}\n"
	rules := "*filter\n:INPUT ACCEPT [0:0]\n-A INPUT -p tcp --dport 22 -j ACCEPT\nCOMMIT\n"
	e := reverttest.New(t)
	e.SetState("nft/table", saved)
	e.SetState("ipt/iptables", rules)
	arm(t, e, op1, "fw-prune")
	// What the prune took out: two iptables rules (the first one was above the second).
	rec := "rv_record " + op1 + " prune.ipt \"iptables$(printf '\\t')filter$(printf '\\t')INPUT$(printf '\\t')-p tcp --dport 8001 -m comment --comment easyrmm:aaaaaaaaaaaa -j ACCEPT\"; " +
		"rv_record " + op1 + " prune.ipt \"iptables$(printf '\\t')filter$(printf '\\t')INPUT$(printf '\\t')-p tcp --dport 8002 -m comment --comment easyrmm:bbbbbbbbbbbb -j ACCEPT\""
	if out, code := e.Run(rec); code != 0 {
		t.Fatal(out)
	}
	e.SetState("nft/table", "table inet easyrmm_fw {\n\tchain input {\n\t\ttype filter hook input priority -10; policy accept;\n\t}\n}\n")
	fire(t, e, op1, "reverted")
	if got := e.StateFile("nft/table"); got != saved {
		t.Errorf("the table:\n%s", got)
	}
	got := e.StateFile("ipt/iptables")
	i1, i2, i22 := strings.Index(got, "--dport 8001"), strings.Index(got, "--dport 8002"), strings.Index(got, "--dport 22")
	if i1 < 0 || i2 < 0 || i22 < 0 || i1 > i2 || i2 > i22 {
		t.Errorf("rules:\n%s", got)
	}
}

package linuxfw

import (
	"bytes"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/reverttest"
)

// These tests run the policy script against the real nft in two network namespaces joined by a veth pair, so a
// blocked port is blocked by the kernel. They need root, ip, nft, bash and python3, and skip without them.

const (
	nsHostIP   = "10.99.77.1"
	nsClientIP = "10.99.77.2"
)

type nsLab struct {
	t       *testing.T
	host    string
	client  string
	env     *reverttest.Env
	script  string
	nftFile string
	state   string
}

func needTools(t *testing.T, tools ...string) {
	t.Helper()
	if os.Geteuid() != 0 {
		t.Skip("needs root")
	}
	for _, tool := range tools {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skipf("needs %s", tool)
		}
	}
}

func sh(t *testing.T, args ...string) string {
	t.Helper()
	out, err := exec.Command(args[0], args[1:]...).CombinedOutput() //nolint:gosec // the test's own commands
	if err != nil {
		t.Fatalf("%s: %v\n%s", strings.Join(args, " "), err, out)
	}
	return string(out)
}

func newLab(t *testing.T) *nsLab {
	t.Helper()
	needTools(t, "ip", "nft", "bash", "python3", "timeout")
	id := uuid.NewString()[:6]
	l := &nsLab{t: t, host: "erh" + id, client: "erc" + id}
	sh(t, "ip", "netns", "add", l.host)
	sh(t, "ip", "netns", "add", l.client)
	t.Cleanup(func() {
		_ = exec.Command("ip", "netns", "del", l.host).Run()
		_ = exec.Command("ip", "netns", "del", l.client).Run()
	})
	sh(t, "ip", "link", "add", "vh"+id, "type", "veth", "peer", "name", "vc"+id)
	sh(t, "ip", "link", "set", "vh"+id, "netns", l.host)
	sh(t, "ip", "link", "set", "vc"+id, "netns", l.client)
	for _, c := range [][]string{
		{l.host, "ip", "link", "set", "lo", "up"}, {l.host, "ip", "addr", "add", nsHostIP + "/24", "dev", "vh" + id}, {l.host, "ip", "link", "set", "vh" + id, "up"},
		{l.client, "ip", "link", "set", "lo", "up"}, {l.client, "ip", "addr", "add", nsClientIP + "/24", "dev", "vc" + id}, {l.client, "ip", "link", "set", "vc" + id, "up"},
	} {
		sh(t, append([]string{"ip", "netns", "exec", c[0]}, c[1:]...)...)
	}
	l.env = reverttest.New(t)
	// The real firewall tools run only in these namespaces: the test stops here if one is the host's own.
	reverttest.AssertPrivateNetns(t, "ip", "netns", "exec", l.client)
	l.env.UseRealTools("ip", "netns", "exec", l.host)
	// The real nft and bash are used here; the rest of the stand-ins (systemctl and the like) stay.
	for _, n := range []string{"nft", "bash", "ufw", "firewall-cmd", "iptables", "ip6tables", "iptables-save", "ip6tables-save"} {
		_ = os.Remove(filepath.Join(l.env.Bin, n))
	}
	l.nftFile = filepath.Join(l.env.Root, "etc-easyrmm", "firewall.nft")
	l.state = filepath.Join(l.env.Root, "fwstate")
	l.env.Extra = []string{
		"EASYRMM_FW_NFT_FILE=" + l.nftFile, "EASYRMM_FW_STATE=" + l.state, "EASYRMM_FW_UNIT_DIR=" + l.env.Units,
		"EASYRMM_FW_HARDENING_FILE=" + filepath.Join(l.env.Root, "no-hardening.nft"),
		"EASYRMM_FW_SSHD_CONF=" + filepath.Join(l.env.Root, "ssh"),
	}
	l.script = filepath.Join(l.env.Root, "fw.sh")
	if err := os.WriteFile(l.script, []byte(scriptWithRevert()), 0o600); err != nil {
		t.Fatal(err)
	}
	return l
}

// run runs the firewall script in the host namespace and returns the result's JSON line and the output.
func (l *nsLab) run(args ...string) (string, string) {
	l.t.Helper()
	cmd := exec.Command("ip", append([]string{"netns", "exec", l.host, "bash", l.script}, args...)...) //nolint:gosec // the test's own command
	cmd.Env = l.env.Environ()
	var out bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &out
	_ = cmd.Run()
	line := ""
	for _, ln := range strings.Split(out.String(), "\n") {
		if strings.HasPrefix(ln, ResultPrefix) {
			line = strings.TrimPrefix(ln, ResultPrefix)
		}
	}
	return line, out.String()
}

func (l *nsLab) result(args ...string) *Result {
	l.t.Helper()
	line, out := l.run(args...)
	r, err := ParseResult(ResultPrefix + line)
	if err != nil {
		l.t.Fatalf("no result: %v\n%s", err, out)
	}
	return r
}

// fire runs the revert the timer would run, in the host namespace.
func (l *nsLab) fire(op string) {
	l.t.Helper()
	cmd := exec.Command("ip", "netns", "exec", l.host, "sh", filepath.Join(l.env.Base, op, "restore.sh")) //nolint:gosec // the test's own command
	cmd.Env = l.env.Environ()
	if out, err := cmd.CombinedOutput(); err != nil {
		l.t.Fatalf("restore: %v\n%s", err, out)
	}
}

func (l *nsLab) hostNft(args ...string) string {
	l.t.Helper()
	return sh(l.t, append([]string{"ip", "netns", "exec", l.host, "nft"}, args...)...)
}

// listen starts a server in the host namespace on the ports: each sends a banner and echoes.
func (l *nsLab) listen(ports ...int) {
	l.t.Helper()
	code := `
import socket, sys, threading
def echo(c):
    try:
        while True:
            d = c.recv(100)
            if not d: break
            c.sendall(d)
    except Exception: pass
def serve(p):
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("0.0.0.0", p)); s.listen(16)
    while True:
        c, _ = s.accept(); c.sendall(b"SSH-2.0-test\r\n"); threading.Thread(target=echo, args=(c,), daemon=True).start()
for p in sys.argv[1:]:
    threading.Thread(target=serve, args=(int(p),), daemon=True).start()
threading.Event().wait()
`
	args := []string{"netns", "exec", l.host, "python3", "-c", code}
	for _, p := range ports {
		args = append(args, fmt.Sprint(p))
	}
	cmd := exec.Command("ip", args...) //nolint:gosec // the test's own command
	if err := cmd.Start(); err != nil {
		l.t.Fatal(err)
	}
	l.t.Cleanup(func() { _ = cmd.Process.Kill(); _ = cmd.Wait() })
	time.Sleep(700 * time.Millisecond)
}

// reach reports whether the client can open a connection to the host's port.
func (l *nsLab) reach(port int) bool {
	l.t.Helper()
	cmd := exec.Command("ip", "netns", "exec", l.client, "timeout", "2", "bash", "-c", fmt.Sprintf("exec 3<>/dev/tcp/%s/%d", nsHostIP, port)) //nolint:gosec // the test's own command
	return cmd.Run() == nil
}

func (l *nsLab) wordsBase(op string, extra ...string) []string {
	return append([]string{"p-op=" + op, "p-window=120", "p-echo=any", "p-vnet=1"}, extra...)
}

func ruleset(l *nsLab) string { return l.hostNft("list", "ruleset") }

func TestPolicyScriptPreviewChangesNothing(t *testing.T) {
	l := newLab(t)
	l.listen(22, 8080)
	before := ruleset(l)
	op := uuid.NewString()
	r := l.result(append([]string{ActionPolicyPreview}, l.wordsBase(op, "p-allow=tcp|22|any|")...)...)
	if !r.OK || r.Policy == nil {
		t.Fatalf("preview: %+v", r)
	}
	if after := ruleset(l); after != before {
		t.Fatalf("the preview changed the firewall:\n%s", after)
	}
	if l.env.Exists(filepath.Join(l.env.Base, op)) || l.env.Exists(l.nftFile) {
		t.Fatal("the preview armed or saved something")
	}
	p := string(r.Policy)
	for _, want := range []string{`"port":"8080"`, `"willBlock":[{`, `"refusals":[]`} {
		if !strings.Contains(p, want) {
			t.Errorf("preview lacks %s:\n%s", want, p)
		}
	}
}

func TestPolicyScriptApplyBlocksAndRevertsWithoutKeep(t *testing.T) {
	l := newLab(t)
	l.listen(22, 8080)
	if !l.reach(8080) {
		t.Fatal("8080 is not reachable before the policy")
	}
	op := uuid.NewString()
	r := l.result(append([]string{ActionPolicyApply}, l.wordsBase(op, "p-allow=tcp|22|any|")...)...)
	if !r.OK || r.Change == nil || r.Change.State != "armed" {
		t.Fatalf("apply: %+v", r)
	}
	if !l.reach(22) {
		t.Error("SSH is cut off by the policy")
	}
	if l.reach(8080) {
		t.Error("8080 is still reachable: the policy blocks nothing")
	}
	if l.env.Exists(l.nftFile) {
		t.Fatal("an un-kept policy was written to disk")
	}
	rules := l.hostNft("list", "chain", "inet", "easyrmm_fw", "input")
	lines := strings.Split(strings.TrimSpace(rules), "\n")
	if last := lines[len(lines)-3]; !strings.Contains(last, "drop") {
		t.Errorf("the drop is not the last rule: %q", last)
	}
	if got := l.env.OpState(op); got != "armed" {
		t.Fatalf("host state %q", got)
	}
	l.fire(op)
	if !l.reach(8080) {
		t.Error("8080 is still blocked after the revert")
	}
	if strings.Contains(ruleset(l), "easyrmm_fw") {
		t.Errorf("the revert left the table:\n%s", ruleset(l))
	}
	if l.env.Exists(l.nftFile) {
		t.Error("the revert left a rules file")
	}
}

func TestPolicyScriptKeepPersistsAndUndoTakesItAway(t *testing.T) {
	l := newLab(t)
	l.listen(22, 8080)
	op := uuid.NewString()
	if r := l.result(append([]string{ActionPolicyApply}, l.wordsBase(op, "p-allow=tcp|22|any|")...)...); !r.OK {
		t.Fatalf("apply: %+v", r)
	}
	r := l.result(ActionPolicyKeep, "p-op="+op)
	if !r.OK || r.Change == nil || r.Change.State != "kept" {
		t.Fatalf("keep: %+v", r)
	}
	saved, err := os.ReadFile(l.nftFile)
	if err != nil || !strings.Contains(string(saved), "easyrmm:policy:") {
		t.Fatalf("the kept policy is not on disk: %v\n%s", err, saved)
	}
	if _, err := os.Stat(filepath.Join(l.state, "policy.json")); err != nil {
		t.Errorf("no record of the kept policy: %v", err)
	}
	if l.env.Exists(filepath.Join(l.env.Base, "current")) {
		t.Error("the lock record is still there after keep")
	}
	if r := l.result(ActionPolicyKeep, "p-op="+op); r.Change == nil || r.Change.State != "kept" {
		t.Errorf("a second keep: %+v", r.Change)
	}
	// Undo is itself a change that goes back unless kept.
	undo := uuid.NewString()
	r = l.result(ActionPolicyUndo, "p-op="+undo, "p-window=120")
	if !r.OK || r.Change == nil || r.Change.State != "armed" {
		t.Fatalf("undo: %+v", r)
	}
	if !l.reach(8080) {
		t.Error("8080 is still blocked after the undo")
	}
	l.fire(undo)
	if l.reach(8080) {
		t.Error("the un-kept undo did not go back: the policy should be on again")
	}
	if r := l.result(ActionPolicyUndo, "p-op="+uuid.NewString(), "p-window=120"); !r.OK {
		t.Fatalf("undo again: %+v", r)
	}
}

func TestPolicyScriptRefusesBeforeChangingAnything(t *testing.T) {
	l := newLab(t)
	l.listen(22)
	before := ruleset(l)
	for _, tc := range []struct {
		name, code string
		words      []string
	}{
		{"no way in", "no_way_in", l.wordsBase(uuid.NewString(), "p-allow=tcp|8080|any|")},
		{"ssh only from a typed address", "no_way_in", l.wordsBase(uuid.NewString(), "p-allow=tcp|22|custom|203.0.113.5")},
		{"virtual networks off without the acknowledgement is fine with no bridges", "", l.wordsBase(uuid.NewString(), "p-allow=tcp|22|any|")},
	} {
		r := l.result(append([]string{ActionPolicyPreview}, tc.words...)...)
		if tc.code == "" {
			if strings.Contains(string(r.Policy), `"refusals":[{`) {
				t.Errorf("%s: refused: %s", tc.name, r.Policy)
			}
			continue
		}
		if !strings.Contains(string(r.Policy), `"code":"`+tc.code+`"`) {
			t.Errorf("%s: no %s in %s", tc.name, tc.code, r.Policy)
		}
		a := l.result(append([]string{ActionPolicyApply}, tc.words...)...)
		if a.OK || a.Code != tc.code {
			t.Errorf("%s: apply answered %+v", tc.name, a)
		}
	}
	if after := ruleset(l); after != before || l.env.Exists(l.nftFile) {
		t.Errorf("a refused apply changed something:\n%s", after)
	}
}

func TestPolicyScriptManagementNetworkAndImports(t *testing.T) {
	l := newLab(t)
	l.listen(22, 8080, 9090, 7000)
	// Another tool's table that allows 9090 with a drop policy, which our drop would hide.
	l.hostNft("add", "table", "inet", "filter")
	l.hostNft("add", "chain", "inet", "filter", "input", "{ type filter hook input priority 0; policy drop; }")
	l.hostNft("add", "rule", "inet", "filter", "input", "iifname", `"lo"`, "accept")
	l.hostNft("add", "rule", "inet", "filter", "input", "ct", "state", "established,related", "accept")
	l.hostNft("add", "rule", "inet", "filter", "input", "tcp", "dport", "22", "accept")
	l.hostNft("add", "rule", "inet", "filter", "input", "tcp", "dport", "9090", "accept", "comment", `"mine"`)
	l.hostNft("add", "set", "inet", "filter", "nothing", "{ type ipv4_addr; }")
	l.hostNft("add", "rule", "inet", "filter", "input", "tcp", "dport", "7000", "ip", "saddr", "@nothing", "accept")
	l.hostNft("add", "rule", "inet", "filter", "input", "tcp", "dport", "7000", "accept")
	// A connection that is open before the policy keeps working after it.
	hold := exec.Command("ip", "netns", "exec", l.client, "python3", "-c", `
import socket, sys
s = socket.create_connection(("`+nsHostIP+`", 7000)); s.recv(100)
sys.stdin.readline(); s.sendall(b"ping\n"); print(s.recv(100).decode().strip(), flush=True)`)
	in, _ := hold.StdinPipe()
	var held bytes.Buffer
	hold.Stdout, hold.Stderr = &held, &held
	if err := hold.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = hold.Process.Kill(); _ = hold.Wait() })
	time.Sleep(500 * time.Millisecond)

	op := uuid.NewString()
	words := l.wordsBase(op, "p-allow=tcp|22|management|", "p-mgmt=10.99.77.0/24")
	prev := l.result(append([]string{ActionPolicyPreview}, words...)...)
	pj := string(prev.Policy)
	if !strings.Contains(pj, `"text":"tcp dport 9090 accept`) || !strings.Contains(pj, `"unparsed":[{`) {
		t.Fatalf("the preview did not list the existing rules:\n%s", pj)
	}
	id := between(pj, `"existingAllows":[{"id":"`, `"`)
	unparsed := between(pj, `"unparsed":[{"id":"`, `"`)
	if id == "" || unparsed == "" {
		t.Fatalf("no rule ids in\n%s", pj)
	}
	// The set rule cannot be copied: apply refuses until it is acknowledged.
	if a := l.result(append([]string{ActionPolicyApply}, words...)...); a.OK || a.Code != "unacknowledged_rules" {
		t.Fatalf("apply without the acknowledgement: %+v", a)
	}
	if strings.Contains(ruleset(l), "easyrmm_fw") {
		t.Fatal("the refused apply made the table")
	}
	words = append(words, "p-ack="+unparsed)
	if a := l.result(append([]string{ActionPolicyApply}, words...)...); !a.OK {
		t.Fatalf("apply: %+v", a)
	}
	for _, port := range []int{22, 9090} {
		if !l.reach(port) {
			t.Errorf("port %d is blocked for the management network", port)
		}
	}
	fmt.Fprintln(in, "go")
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) && !strings.Contains(held.String(), "ping") {
		time.Sleep(100 * time.Millisecond)
	}
	if !strings.Contains(held.String(), "ping") {
		t.Errorf("a connection made before the policy did not survive it: %q", held.String())
	}
	// A client outside the management network sees only what the policy allows: the same client, new address.
	sh(t, "ip", "netns", "exec", l.client, "ip", "addr", "flush", "dev", firstDev(t, l.client))
	sh(t, "ip", "netns", "exec", l.client, "ip", "addr", "add", "10.99.77.200/25", "dev", firstDev(t, l.client))
	sh(t, "ip", "netns", "exec", l.client, "ip", "route", "replace", "10.99.77.0/24", "dev", firstDev(t, l.client))
	if !l.reach(22) {
		t.Error("an address in the management network is cut")
	}
	_ = io.Closer(in).Close()
	if got := l.hostNft("list", "chain", "inet", "easyrmm_fw", "input"); !strings.Contains(got, `comment "easyrmm:policy:keep:`) || strings.Contains(got, "mine") {
		t.Errorf("the import is not tagged as the policy's:\n%s", got)
	}
}

func TestPolicyScriptDisablingAnExistingRuleBlocksIt(t *testing.T) {
	l := newLab(t)
	l.listen(22, 9090)
	l.hostNft("add", "table", "inet", "filter")
	l.hostNft("add", "chain", "inet", "filter", "input", "{ type filter hook input priority 0; policy accept; }")
	l.hostNft("add", "rule", "inet", "filter", "input", "tcp", "dport", "9090", "accept")
	op := uuid.NewString()
	words := l.wordsBase(op, "p-allow=tcp|22|any|")
	prev := l.result(append([]string{ActionPolicyPreview}, words...)...)
	id := between(string(prev.Policy), `"existingAllows":[{"id":"`, `"`)
	if id == "" {
		t.Fatalf("no existing allow in %s", prev.Policy)
	}
	if !strings.Contains(string(prev.Policy), `"offered":true`) {
		t.Fatalf("the rule is not offered: %s", prev.Policy)
	}
	if a := l.result(append(append([]string{ActionPolicyApply}, words...), "p-drop="+id)...); !a.OK {
		t.Fatalf("apply: %+v", a)
	}
	if l.reach(9090) {
		t.Error("a disabled rule still lets traffic in")
	}
	if !strings.Contains(l.hostNft("list", "table", "inet", "filter"), "dport 9090 accept") {
		t.Error("the original rule was removed: nothing existing is ever deleted")
	}
}

func TestPolicyScriptPingChoices(t *testing.T) {
	l := newLab(t)
	l.listen(22)
	ping := func() bool {
		return exec.Command("ip", "netns", "exec", l.client, "ping", "-c", "1", "-W", "1", nsHostIP).Run() == nil //nolint:gosec // the test's own command
	}
	if _, err := exec.LookPath("ping"); err != nil {
		t.Skip("needs ping")
	}
	words := []string{"p-op=" + uuid.NewString(), "p-window=120", "p-echo=block", "p-vnet=1", "p-allow=tcp|22|any|"}
	if a := l.result(append([]string{ActionPolicyApply}, words...)...); !a.OK {
		t.Fatalf("apply: %+v", a)
	}
	if ping() {
		t.Error("ping is answered although it is blocked")
	}
}

func between(s, a, b string) string {
	i := strings.Index(s, a)
	if i < 0 {
		return ""
	}
	s = s[i+len(a):]
	j := strings.Index(s, b)
	if j < 0 {
		return ""
	}
	return s[:j]
}

func firstDev(t *testing.T, ns string) string {
	t.Helper()
	out := sh(t, "ip", "netns", "exec", ns, "ip", "-o", "link", "show")
	for _, ln := range strings.Split(out, "\n") {
		f := strings.Fields(ln)
		if len(f) > 1 && !strings.HasPrefix(f[1], "lo") {
			return strings.TrimSuffix(strings.Split(f[1], "@")[0], ":")
		}
	}
	t.Fatal("no device")
	return ""
}

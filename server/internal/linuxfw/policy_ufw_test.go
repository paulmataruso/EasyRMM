package linuxfw

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/reverttest"
)

// The ufw proof runs in a privileged container with its own network namespace and a real ufw (image
// easyrmm-ufwtest:local, or EASYRMM_TEST_UFW_IMAGE: ubuntu with ufw, iptables, iproute2 and python3). The
// keep-or-revert stand-ins for systemctl stay, since a container has no systemd. It skips without docker or the image.

const ufwProof = `
set -u
# Never touch the host's own network: its docker0 bridge is not there in a container of its own.
if [ -e /sys/class/net/docker0 ]; then echo 'FAIL: this is the host network'; exit 1; fi
FW="bash $ROOT/fw.sh"
fail=0
chk() { if eval "$2"; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi; }
res() { tail -1 | grep -o '"ok":[a-z]*\|"state":"[a-z_]*"\|"code":"[a-z_]*"\|"error":"[^"]*"' | tr '\n' ' '; }
snap() { { ufw status verbose; grep -E '^DEFAULT_INPUT_POLICY' /etc/default/ufw; cat /etc/ufw/user.rules /etc/ufw/user6.rules; } 2>&1; }
fire() { sh "$RV_BASE/$1/restore.sh" >/dev/null 2>&1; }
python3 -c '
import socket, threading
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("0.0.0.0", 22)); s.listen(8)
while True:
    c, _ = s.accept(); c.sendall(b"SSH-2.0-test\r\n")
' &
sleep 1
ufw --force enable >/dev/null
ufw default allow incoming >/dev/null
ufw allow 9999/tcp >/dev/null
snap > $ROOT/before
W="p-window=60 p-echo=any p-vnet=1 p-allow=tcp|22|any| p-allow=tcp|8443|custom|203.0.113.0/24 p-mgmt=10.88.0.0/24"
OP1=aaaaaaaa-1111-4222-8333-000000000001
OP2=bbbbbbbb-1111-4222-8333-000000000002
OP3=cccccccc-1111-4222-8333-000000000003
OP4=dddddddd-1111-4222-8333-000000000004

out=$($FW policy_preview p-op=$OP1 $W | tail -1)
chk "preview names ufw" "echo '$out' | grep -q '\"backend\":\"ufw\"'"
chk "preview has no refusal" "echo '$out' | grep -q '\"refusals\":\[\]'"
snap > $ROOT/now; chk "preview changes nothing" "diff -q $ROOT/before $ROOT/now >/dev/null"

echo "apply: $($FW policy_apply p-op=$OP1 $W | res)"
chk "default is deny" "ufw status verbose | grep -q 'deny (incoming)'"
chk "the policy's rules are in" "[ \"\$(ufw status numbered | grep -c easyrmm-policy-aaaaaaaa)\" -ge 3 ]"
chk "the rule that was there stays" "ufw status | grep -q 9999/tcp"
chk "ufw is still on" "ufw status | head -1 | grep -q active"
fire $OP1
snap > $ROOT/now; chk "an un-kept apply is reverted exactly" "diff $ROOT/before $ROOT/now"
chk "host state is reverted" "[ \"\$(cat $RV_BASE/$OP1/state)\" = reverted ]"

echo "apply 2 and keep: $($FW policy_apply p-op=$OP2 $W | res) $($FW policy_keep p-op=$OP2 | res)"
snap > $ROOT/kept
echo "second apply: $($FW policy_apply p-op=eeeeeeee-1111-4222-8333-000000000005 $W | res)"
second=$($FW policy_apply p-op=eeeeeeee-1111-4222-8333-000000000005 $W | tail -1)
chk "a second apply is refused" "echo '$second' | grep -q policy_exists"

echo "undo, not kept: $($FW policy_undo p-op=$OP3 p-window=60 | res)"
chk "the undo took the rules away" "[ \"\$(ufw status numbered | grep -c easyrmm-policy-)\" -eq 0 ]"
fire $OP3
snap > $ROOT/now; chk "an un-kept undo puts the policy back exactly" "diff $ROOT/kept $ROOT/now"

echo "undo, kept: $($FW policy_undo p-op=$OP4 p-window=60 | res) $($FW policy_keep p-op=$OP4 | res)"
snap > $ROOT/now; chk "after a kept undo the start is back" "diff $ROOT/before $ROOT/now"
[ "$fail" = 0 ] && echo UFW-PROOF-OK
`

func TestPolicyScriptUfwInAContainer(t *testing.T) {
	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("needs docker")
	}
	image := os.Getenv("EASYRMM_TEST_UFW_IMAGE")
	if image == "" {
		image = "easyrmm-ufwtest:local"
	}
	if err := exec.Command("docker", "image", "inspect", image).Run(); err != nil { //nolint:gosec // the test's own command
		t.Skipf("needs the image %s (ubuntu with ufw, iptables, iproute2, python3)", image)
	}
	env := reverttest.New(t)
	// Real ufw, iptables and the rest: only the stand-ins for systemd stay.
	entries, _ := os.ReadDir(env.Bin)
	for _, e := range entries {
		if e.Name() != "systemctl" && e.Name() != "systemd-detect-virt" {
			_ = os.Remove(filepath.Join(env.Bin, e.Name()))
		}
	}
	if err := os.WriteFile(filepath.Join(env.Root, "fw.sh"), []byte(scriptWithRevert()), 0o600); err != nil {
		t.Fatal(err)
	}
	var prelude strings.Builder
	prelude.WriteString("export ROOT=" + env.Root + "\n")
	for _, kv := range env.Environ() {
		if strings.HasPrefix(kv, "PATH=") || strings.HasPrefix(kv, "HOME=") {
			continue
		}
		k, v, _ := strings.Cut(kv, "=")
		prelude.WriteString("export " + k + "='" + v + "'\n")
	}
	prelude.WriteString("export PATH=" + env.Bin + ":$PATH\n")
	if err := os.WriteFile(filepath.Join(env.Root, "run.sh"), []byte(prelude.String()+ufwProof), 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("docker", "run", "--rm", "--privileged", "-v", env.Root+":"+env.Root, image, "bash", filepath.Join(env.Root, "run.sh")) //nolint:gosec // the test's own command
	out, err := cmd.CombinedOutput()
	t.Logf("%s", out)
	if err != nil || !strings.Contains(string(out), "UFW-PROOF-OK") || strings.Contains(string(out), "FAIL:") {
		t.Fatalf("the ufw proof failed: %v", err)
	}
}

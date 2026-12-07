package linuxfw

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// Real `ss -Hltnp` output from computers with sshd on two ports, with a socket-activated ssh.socket, and with
// IPv6 listeners. The port is the last colon-separated part of the fourth column.
const ssTwoPorts = `LISTEN 0      128          0.0.0.0:2222       0.0.0.0:*    users:(("sshd",pid=812,fd=3))
LISTEN 0      128          0.0.0.0:22         0.0.0.0:*    users:(("sshd",pid=812,fd=5))
LISTEN 0      128             [::]:2222          [::]:*    users:(("sshd",pid=812,fd=4))
LISTEN 0      128             [::]:22            [::]:*    users:(("sshd",pid=812,fd=6))
LISTEN 0      4096   127.0.0.54:53         0.0.0.0:*    users:(("systemd-resolve",pid=401,fd=17))
LISTEN 0      511          0.0.0.0:443        0.0.0.0:*    users:(("nginx",pid=700,fd=6))`

// With socket activation the listener belongs to systemd (pid 1), not sshd.
const ssSocketActivated = `LISTEN 0      4096               *:2222             *:*    users:(("systemd",pid=1,fd=71))
LISTEN 0      4096               *:22               *:*    users:(("systemd",pid=1,fd=70))`

const ssIPv6Only = `LISTEN 0      128             [::]:2200          [::]:*    users:(("sshd",pid=90,fd=3))
LISTEN 0      128   [fe80::1]%eth0:2201          [::]:*    users:(("sshd",pid=90,fd=4))`

func sshPortsOf(t *testing.T, sb *sandbox) []string {
	t.Helper()
	r, _ := sb.run("rules", "time-limit=120")
	if !r.OK {
		t.Fatalf("%+v", r)
	}
	return r.SSHPorts
}

func writeSSHConf(t *testing.T, sb *sandbox, files map[string]string) {
	t.Helper()
	for name, body := range files {
		path := filepath.Join(sb.dir, "ssh", name)
		if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

func TestSSHPortsFromListeningSockets(t *testing.T) {
	for name, tc := range map[string]struct {
		ss   string
		want []string
	}{
		"two ports, IPv4 and IPv6": {ssTwoPorts, []string{"22", "2222"}},
		"IPv6 only":                {ssIPv6Only, []string{"2200", "2201"}},
	} {
		sb := newSandbox(t, map[string]string{"ufw": fakeUFW, "ss": "cat <<'EOT'\n" + tc.ss + "\nEOT"})
		if got := sshPortsOf(t, sb); !slices.Equal(got, tc.want) {
			t.Errorf("%s: %v, want %v", name, got, tc.want)
		}
	}
}

// ss shows systemd as the owner of a socket-activated sshd's listeners: the ports come from the socket unit.
func TestSSHPortsWithSocketActivation(t *testing.T) {
	sb := newSandbox(t, map[string]string{"ufw": fakeUFW, "ss": "cat <<'EOT'\n" + ssSocketActivated + "\nEOT",
		"systemctl": `echo "Listen=[::]:22 (Stream)"; echo "Listen=0.0.0.0:22 (Stream)"; echo "Listen=[::]:2222 (Stream)"; echo "Listen=0.0.0.0:2222 (Stream)"`})
	if got := sshPortsOf(t, sb); !slices.Equal(got, []string{"22", "2222"}) {
		t.Errorf("socket unit: %v", got)
	}
}

func TestSSHPortsFromTheConfigurationFiles(t *testing.T) {
	sb := newSandbox(t, map[string]string{"ufw": fakeUFW})
	writeSSHConf(t, sb, map[string]string{
		"sshd_config": "Include /etc/ssh/sshd_config.d/*.conf\n# Port 9999\nPort 22 # the usual one\nListenAddress 0.0.0.0\nListenAddress [::]:2300\nListenAddress 10.0.0.5:2400\nListenAddress ::1\n" +
			"Match User bob\n    Port 7777\n",
		"sshd_config.d/10-extra.conf": "port 2222\nPORT 2223\n",
	})
	want := []string{"22", "2222", "2223", "2300", "2400"}
	if got := sshPortsOf(t, sb); !slices.Equal(got, want) {
		t.Errorf("%v, want %v", got, want)
	}
}

// Nothing says a port: none is reported (the console never guesses), though the safety checks assume 22.
func TestSSHPortsNoneWhenNothingSays(t *testing.T) {
	sb := newSandbox(t, map[string]string{"ufw": fakeUFW, "ss": "echo 'LISTEN 0 511 0.0.0.0:443 0.0.0.0:* users:((\"nginx\",pid=7,fd=6))'"})
	if got := sshPortsOf(t, sb); len(got) != 0 {
		t.Errorf("%v", got)
	}
}

// The wizard's preview refuses a policy that was made for fewer ports than sshd uses now, and reports the real ones.
func TestPolicyPreviewRefusesWhenSSHHasAnotherPort(t *testing.T) {
	sb := newSandbox(t, map[string]string{"nft": fakeNFT, "ss": "cat <<'EOT'\n" + ssTwoPorts + "\nEOT"})
	sb.full, sb.rv = true, true
	base := []string{"p-op=4f0c1c0e-0000-4000-8000-000000000001", "p-window=120", "p-echo=management", "p-vnet=0", "p-mgmt=172.16.0.45/32", "p-allow=tcp|22|management|172.16.0.45/32"}
	r, _ := sb.run(append([]string{ActionPolicyPreview}, append(base, "p-sshport=22")...)...)
	pol := string(r.Policy)
	if !r.OK || !strings.Contains(pol, `"code":"ssh_ports_changed"`) || !strings.Contains(pol, "port 2222") || !strings.Contains(pol, `"sshPorts":["22","2222"]`) {
		t.Fatalf("%+v\n%s", r, pol)
	}
	r, _ = sb.run(append([]string{ActionPolicyPreview}, append(base, "p-sshport=22", "p-sshport=2222")...)...)
	if !r.OK || strings.Contains(string(r.Policy), "ssh_ports_changed") {
		t.Fatalf("both ports given: %+v\n%s", r, r.Policy)
	}
	// The apply stops before it changes anything.
	r, calls := sb.run(append([]string{ActionPolicyApply}, append(base, "p-sshport=22")...)...)
	if r.OK || strings.Contains(calls, "nft -f") {
		t.Fatalf("apply: %+v\n%s", r, calls)
	}
}

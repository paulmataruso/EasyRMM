package hvssh

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"text/template"
	"time"

	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// The container test of the real install flow: the host's agent logs in over SSH to a Debian 12 and a Rocky Linux 9 machine that boot
// systemd, runs the checks and the install, and the machine runs the real install.sh (the server's own template) against a stand-in
// server. It needs Docker, so it runs only when HVSSH_CONTAINERS=1 (CI sets it). The containers are named a7-hvssh-* and removed at the
// end. Nothing here touches the host's network namespace or its firewall: a container has its own, and the stand-in server is an
// ordinary listener on the docker bridge.

const stubAgent = `#!/bin/sh
# A stand-in for the EasyRMM agent program: it records how it was called, so the test can see where the token went.
case "$1" in
install)
	printf 'env_token=%s\nargv=%s\n' "${EASYRMM_TOKEN:-}" "$*" > /root/stub-agent.out
	;;
version) echo "stub-agent 0.0.0" ;;
esac
exit 0
`

// stubServer is the EasyRMM server as far as install.sh sees it: the installer, the agent program, its checksums and the authority, behind a
// certificate of its own that the guest checks by public-key pin.
type stubServer struct {
	URL, Pin string
	token    string
	mu       sync.Mutex
	tokens   []string
	ln       net.Listener
}

func newStubServer(t *testing.T, gateway string) *stubServer {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tpl := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "stub"}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IPAddresses: []net.IP{net.ParseIP(gateway)}, KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, _ := x509.ParseCertificate(der)
	sum := sha256.Sum256(cert.RawSubjectPublicKeyInfo)
	ln, err := net.Listen("tcp", "0.0.0.0:0")
	if err != nil {
		t.Fatal(err)
	}
	s := &stubServer{ln: ln, Pin: "sha256//" + base64.StdEncoding.EncodeToString(sum[:])}
	s.URL = "https://" + net.JoinHostPort(gateway, fmt.Sprint(ln.Addr().(*net.TCPAddr).Port))

	tmpl, err := os.ReadFile(filepath.Join("..", "..", "server", "internal", "httpapi", "agentapi", "install.sh.tmpl"))
	if err != nil {
		t.Fatal(err)
	}
	var script bytes.Buffer
	if err := template.Must(template.New("install.sh").Parse(string(tmpl))).Execute(&script, struct {
		Server string
		HTTPS  bool
		Pin    string
		KeyPin string
	}{s.URL, true, s.Pin, ""}); err != nil {
		t.Fatal(err)
	}
	agentSum := sha256.Sum256([]byte(stubAgent))
	var sums strings.Builder
	for _, a := range []string{"amd64", "arm64", "arm", "386"} {
		fmt.Fprintf(&sums, "%s  easyrmm-agent-linux-%s\n", hex.EncodeToString(agentSum[:]), a)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/agent/v1/install.sh", func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(script.Bytes()) })
	authed := func(body func() []byte) http.HandlerFunc {
		return func(w http.ResponseWriter, r *http.Request) {
			s.mu.Lock()
			s.tokens = append(s.tokens, r.Header.Get("X-Easyrmm-Token"))
			ok := s.token != "" && r.Header.Get("X-Easyrmm-Token") == s.token
			s.mu.Unlock()
			if !ok {
				http.Error(w, "no", http.StatusForbidden)
				return
			}
			_, _ = w.Write(body())
		}
	}
	mux.HandleFunc("GET /api/agent/v1/download/SHA256SUMS", authed(func() []byte { return []byte(sums.String()) }))
	mux.HandleFunc("GET /api/agent/v1/download/{file}", authed(func() []byte { return []byte(stubAgent) }))
	mux.HandleFunc("GET /api/agent/v1/ca.pem", authed(func() []byte { return []byte("-----BEGIN CERTIFICATE-----\nstub\n-----END CERTIFICATE-----\n") }))
	srv := &http.Server{Handler: mux, TLSConfig: &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}}, MinVersion: tls.VersionTLS12}}
	go func() { _ = srv.ServeTLS(ln, "", "") }()
	t.Cleanup(func() { _ = srv.Close() })
	return s
}

func (s *stubServer) setToken(tok string) {
	s.mu.Lock()
	s.token, s.tokens = tok, nil
	s.mu.Unlock()
}

func (s *stubServer) tokensSeen() []string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]string(nil), s.tokens...)
}

// machine is a container that boots systemd and runs sshd.
type machine struct {
	t    *testing.T
	name string
	ip   string
}

func docker(t *testing.T, stdin string, args ...string) string {
	t.Helper()
	cmd := exec.Command("docker", args...)
	if stdin != "" {
		cmd.Stdin = strings.NewReader(stdin)
	}
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("docker %s: %v\n%s", strings.Join(args[:min(len(args), 3)], " "), err, out)
	}
	return string(out)
}

func startMachine(t *testing.T, distro string) *machine {
	t.Helper()
	image := "a7-hvssh-" + distro
	docker(t, "", "build", "-q", "-t", image, filepath.Join("testdata", distro))
	name := fmt.Sprintf("a7-hvssh-%s-%d", distro, time.Now().UnixNano()%1_000_000)
	docker(t, "", "run", "-d", "--name", name, "--privileged", "--cgroupns=host", "-v", "/sys/fs/cgroup:/sys/fs/cgroup:rw", "--tmpfs", "/run", "--tmpfs", "/run/lock", image)
	t.Cleanup(func() { _ = exec.Command("docker", "rm", "-f", name).Run() })
	m := &machine{t: t, name: name}
	for i := 0; ; i++ {
		out, _ := exec.Command("docker", "exec", name, "systemctl", "is-system-running").CombinedOutput()
		if s := strings.TrimSpace(string(out)); s == "running" || s == "degraded" {
			break
		}
		if i > 90 {
			t.Fatalf("%s did not finish booting: %s", name, out)
		}
		time.Sleep(time.Second)
	}
	m.sh("systemctl start ssh 2>/dev/null || systemctl start sshd")
	for i := 0; i < 30 && m.shStatus("ss -ltn | grep -q ':22 '") != 0; i++ {
		time.Sleep(time.Second)
	}
	m.ip = strings.TrimSpace(docker(t, "", "inspect", "-f", "{{.NetworkSettings.Networks.bridge.IPAddress}}", name))
	// A user that needs a sudo password, one with no sudo, and one with sudo and no password.
	m.sh(`useradd -m -s /bin/bash hvtest && useradd -m -s /bin/bash nosudo && useradd -m -s /bin/bash ntest`)
	docker(t, hostPW+"\n", "exec", "-i", name, "sh", "-c", "read p; echo hvtest:$p | chpasswd; echo nosudo:$p | chpasswd; echo ntest:$p | chpasswd")
	m.sh(`mkdir -p /etc/sudoers.d && echo 'hvtest ALL=(ALL) ALL' > /etc/sudoers.d/hvtest && echo 'ntest ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/ntest && chmod 440 /etc/sudoers.d/*`)
	return m
}

func (m *machine) sh(script string) string {
	m.t.Helper()
	return docker(m.t, "", "exec", m.name, "sh", "-c", script)
}

func (m *machine) shStatus(script string) int {
	err := exec.Command("docker", "exec", m.name, "sh", "-c", script).Run()
	if err == nil {
		return 0
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) {
		return ee.ExitCode()
	}
	return 255
}

// hostKeys are the machine's SSH host key fingerprints, as ssh-keygen prints them.
func (m *machine) hostKeys() []string {
	var out []string
	for _, line := range strings.Split(m.sh("for f in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf $f; done"), "\n") {
		if f := strings.Fields(line); len(f) >= 2 {
			out = append(out, f[1])
		}
	}
	return out
}

func (m *machine) manager() *Manager {
	return NewManager(Config{
		Host: newHostView(),
		DialTarget: func(ctx context.Context, _ netip.Addr, _ string, to netip.AddrPort) (net.Conn, error) {
			c, err := (&net.Dialer{}).DialContext(ctx, "tcp", net.JoinHostPort(m.ip, "22"))
			if err != nil {
				return nil, err
			}
			return remoteConn{Conn: c, remote: net.TCPAddrFromAddrPort(to)}, nil
		},
	})
}

func TestRealInstallFlowInContainers(t *testing.T) {
	if os.Getenv("HVSSH_CONTAINERS") == "" {
		t.Skip("set HVSSH_CONTAINERS=1 to run the container test (needs Docker)")
	}
	gateway := strings.TrimSpace(docker(t, "", "network", "inspect", "bridge", "-f", "{{(index .IPAM.Config 0).Gateway}}"))
	for _, distro := range []string{"debian12", "rocky9"} {
		t.Run(distro, func(t *testing.T) { realFlow(t, distro, gateway) })
	}
}

func realFlow(t *testing.T, distro, gateway string) {
	m := startMachine(t, distro)
	srv := newStubServer(t, gateway)
	mgr := m.manager()
	keys := m.hostKeys()
	fp := ""

	t.Run("probe shows a key the machine has, and sends nothing", func(t *testing.T) {
		r := parse(t, mgr.ProbeHandler(ctx, mustJSON(map[string]any{"vmId": testVM, "sshAddress": guestAddr})))
		if !r.OK {
			t.Fatalf("%s %s", r.Code, r.Message)
		}
		var d hvaccess.VMAgentSSHProbeResult
		_ = json.Unmarshal(r.Data, &d)
		fp = d.HostKey
		found := false
		for _, k := range keys {
			found = found || k == fp
		}
		if !found || !strings.HasPrefix(d.Banner, "SSH-2.0-OpenSSH") {
			t.Errorf("key %s (the machine has %v), banner %q", fp, keys, d.Banner)
		}
	})

	// over is a complete request with the changes of a case; a nil value takes a key out.
	over := func(extra map[string]any) []byte {
		o := map[string]any{"vmId": testVM, "sshAddress": guestAddr, "sshPort": 22, "sshHostKey": fp, "guestUser": "hvtest", "guestPassword": hostPW,
			"serverUrl": srv.URL, "curlPin": srv.Pin}
		for k, v := range extra {
			if v == nil {
				delete(o, k)
			} else {
				o[k] = v
			}
		}
		return mustJSON(o)
	}
	pre := func(extra map[string]any) result {
		t.Helper()
		r := parse(t, mgr.PreflightHandler(ctx, over(extra)))
		noSecrets(t, "the result", r.raw, hostPW, sudoPW, tokenValue)
		return r
	}

	t.Run("the real refusals", func(t *testing.T) {
		if r := pre(map[string]any{"guestPassword": "wrong-" + hostPW}); r.OK || r.Code != "guest_auth_failed" {
			t.Errorf("wrong password: %+v", r)
		}
		if r := pre(map[string]any{"sshHostKey": "SHA256:" + strings.Repeat("A", 43)}); r.OK || r.Code != "host_key_changed" {
			t.Errorf("another key: %+v", r)
		}
		if _, code, _ := redOf(t, pre(map[string]any{"sudoPassword": "wrong-sudo"})); code != "sudo_password_wrong" {
			t.Errorf("wrong sudo password: %s", code)
		}
		if step, code, _ := redOf(t, pre(map[string]any{"guestUser": "nosudo"})); step != "sudo" || code != "no_sudo" {
			t.Errorf("an account with no sudo: %s %s", step, code)
		}
		bad := map[string]struct{ url, pin, want string }{
			"no route":      {"https://" + net.JoinHostPort(gateway, "1"), srv.Pin, "guest_no_route"},
			"no dns":        {"https://no-such-name.invalid", "", "guest_no_dns"},
			"a wrong pin":   {srv.URL, "sha256//" + strings.Repeat("A", 43) + "=", "guest_tls_refused"},
			"no pin at all": {srv.URL, "", "guest_tls_refused"},
		}
		for name, c := range bad {
			e := map[string]any{"serverUrl": c.url, "curlPin": c.pin}
			if c.pin == "" {
				e["curlPin"] = nil
			}
			if step, code, _ := redOf(t, pre(e)); step != "server" || code != c.want {
				t.Errorf("%s: %s %s, want %s", name, step, code, c.want)
			}
		}
	})

	t.Run("key authentication", func(t *testing.T) {
		pemB64, pub := pemOf(t, "")
		m.sh("mkdir -p /home/hvtest/.ssh && chmod 700 /home/hvtest/.ssh")
		docker(t, string(ssh.MarshalAuthorizedKey(pub)), "exec", "-i", m.name, "sh", "-c", "cat > /home/hvtest/.ssh/authorized_keys && chown -R hvtest /home/hvtest/.ssh && chmod 600 /home/hvtest/.ssh/authorized_keys")
		if _, code, _ := redOf(t, pre(map[string]any{"guestPassword": nil, "sshPrivateKey": pemB64, "sudoPassword": hostPW})); code != "" {
			t.Errorf("a key with the sudo password: %s", code)
		}
	})

	var firstID = "ab12cd34-1111-2222-3333-444455556666"
	t.Run("a green check, then the install runs the real install.sh", func(t *testing.T) {
		if step, code, _ := redOf(t, pre(nil)); code != "" {
			t.Fatalf("the check is red at %s: %s", step, code)
		}
		srv.setToken(tokenValue)
		r := parse(t, mgr.InstallHandler(ctx, over(map[string]any{"installId": firstID, "token": tokenValue})))
		noSecrets(t, "the result", r.raw, hostPW, sudoPW, tokenValue)
		if !r.OK {
			t.Fatalf("%s %s", r.Code, r.Message)
		}
		for i := 0; i < 90 && m.shStatus("test -e /root/stub-agent.out") != 0; i++ {
			time.Sleep(time.Second)
		}
		out := m.sh("cat /root/stub-agent.out")
		if !strings.Contains(out, "env_token="+tokenValue+"\n") {
			t.Errorf("the agent program did not get the token in its environment:\n%s", strings.ReplaceAll(out, tokenValue, "<token>"))
		}
		if strings.Contains(strings.SplitN(out, "argv=", 2)[1], tokenValue) {
			t.Error("the token is on the agent program's command line")
		}
		if seen := srv.tokensSeen(); len(seen) < 2 || seen[0] != tokenValue {
			t.Errorf("the downloads did not carry the token in its header: %d requests", len(seen))
		}
		id8 := firstID[:8]
		if s := m.shStatus("test -e /run/easyrmm-install-" + id8 + ".tok -o -e /run/easyrmm-install-" + id8 + ".sh"); s == 0 {
			t.Error("the token file or the script is still there")
		}
		if m.shStatus("test -x /usr/local/bin/easyrmm-agent") != 0 {
			t.Error("install.sh did not install the program")
		}
		// The unit ran by itself: its output is in the journal, and the install ended on its own after the SSH session was gone.
		if log := m.sh("journalctl -u easyrmm-install-" + id8 + " --no-pager 2>&1 || true"); !strings.Contains(log, "easyrmm: downloading easyrmm-agent-linux-") || !strings.Contains(log, "stub-agent 0.0.0") {
			t.Errorf("the install's unit did not run install.sh:\n%s", log)
		}
		// What a defender could read afterwards: no secret in the journal, any log, any process list.
		for _, secret := range []string{tokenValue, hostPW} {
			// The secret goes in on standard input, so this scan's own command line does not hold it.
			leak := docker(t, secret+"\n", "exec", "-i", m.name, "sh", "-c",
				`read s; printf %s "$s" > /root/.pat; (journalctl --no-pager; cat /var/log/auth.log /var/log/secure /var/log/syslog 2>/dev/null; cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' ' ') | grep -c -F -f /root/.pat || true; rm -f /root/.pat`)
			if strings.TrimSpace(leak) != "0" {
				t.Errorf("a secret is readable afterwards (%s lines)", strings.TrimSpace(leak))
			}
		}
	})

	t.Run("a second check sees the agent, and the clean-up leaves it", func(t *testing.T) {
		// The stub installer leaves only the program: not an installed, running, enrolled agent, so a partial one, which the install repairs.
		var pf hvaccess.VMAgentSSHPreflightResult
		if err := json.Unmarshal(pre(nil).Data, &pf); err != nil || !pf.Ok || pf.Step != "agent" || pf.Code != "partially_installed" {
			t.Errorf("%+v %v", pf, err)
		}
		other := "ffff0000-1111-2222-3333-444455556666"
		// Leftovers of another install, as a cut would leave them, and a failed unit.
		m.sh("echo x > /run/easyrmm-install-ffff0000.tok; echo x > /run/easyrmm-install-ffff0000.sh; systemd-run --unit easyrmm-install-ffff0000 /bin/false; sleep 1; echo y > /run/easyrmm-install-aaaa1111.sh")
		r := parse(t, mgr.CleanupHandler(ctx, mustJSON(map[string]any{"vmId": testVM, "installId": other, "sshAddress": guestAddr, "sshHostKey": fp,
			"guestUser": "hvtest", "guestPassword": hostPW})))
		if !r.OK {
			t.Fatalf("%s %s", r.Code, r.Message)
		}
		var d hvaccess.VMAgentSSHCleanupResult
		_ = json.Unmarshal(r.Data, &d)
		if !d.Ok || d.Removed < 2 {
			t.Errorf("%+v", d)
		}
		if m.shStatus("test -e /run/easyrmm-install-ffff0000.tok -o -e /run/easyrmm-install-ffff0000.sh") == 0 {
			t.Error("the install's files are still there")
		}
		if m.shStatus("test -e /run/easyrmm-install-aaaa1111.sh") != 0 {
			t.Error("another install's file was removed")
		}
		if m.shStatus("test -x /usr/local/bin/easyrmm-agent") != 0 {
			t.Error("the clean-up touched the agent")
		}
		if m.shStatus("systemctl is-failed easyrmm-install-ffff0000.service >/dev/null 2>&1") == 0 {
			t.Error("the failed unit is still listed")
		}
	})

	t.Run("sudo with no password installs with none sent", func(t *testing.T) {
		m.sh("rm -f /usr/local/bin/easyrmm-agent /root/stub-agent.out")
		second := "cd34ef56-1111-2222-3333-444455556666"
		srv.setToken("ert_second-token-0123456789abcdef")
		r := parse(t, mgr.InstallHandler(ctx, over(map[string]any{"guestUser": "ntest", "installId": second, "token": "ert_second-token-0123456789abcdef"})))
		if !r.OK {
			t.Fatalf("%s %s", r.Code, r.Message)
		}
		for i := 0; i < 90 && m.shStatus("test -e /root/stub-agent.out") != 0; i++ {
			time.Sleep(time.Second)
		}
		if !strings.Contains(m.sh("cat /root/stub-agent.out"), "env_token=ert_second-token-0123456789abcdef") {
			t.Error("the second install did not reach the agent program")
		}
	})
}

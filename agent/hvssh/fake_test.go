package hvssh

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"net"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"

	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/agent/hvrelay"
)

const (
	testVM     = "bd4adb1b-3664-40c3-9725-ee3a5e542051"
	otherVM    = "8cbfa836-9d48-45a7-a280-dac6cfffcba2"
	guestAddr  = "10.77.0.12"
	guestMAC   = "00155d010203"
	installID  = "ab12cd34-1111-2222-3333-444455556666"
	serverURL  = "https://rmm.example.com"
	hostPW     = "hunter2-login"
	sudoPW     = "s3cret-sudo"
	tokenValue = "ert_0123456789abcdef0123456789abcdef"
	userName   = "hvtest"
)

// hostView is a Hyper-V host with one internal switch, the host's own address on it, and one VM with one adapter.
type hostView struct {
	mu   sync.Mutex
	snap hvrelay.Snapshot
}

func newHostView() *hostView {
	return &hostView{snap: hvrelay.Snapshot{
		VM: &hvrelay.VM{ID: testVM, Name: "lin-a", State: "Running", Adapters: []hvrelay.Adapter{{MAC: guestMAC, Switch: "Int", SwitchType: "internal"}}},
		Ifs: []hvrelay.HostIf{
			{Index: 12, Alias: "vEthernet (Int)", Switch: "Int", Addrs: []netip.Prefix{netip.MustParsePrefix("10.77.0.1/24")}},
			{Index: 5, Alias: "Ethernet", Addrs: []netip.Prefix{netip.MustParsePrefix("172.16.0.85/24")}},
		},
		Neighbors: []hvrelay.Neighbor{
			{Addr: netip.MustParseAddr(guestAddr), MAC: guestMAC, IfIndex: 12, State: 5},
			{Addr: netip.MustParseAddr("10.77.0.99"), MAC: "00155d999999", IfIndex: 12, State: 5}, // another machine's
		},
	}}
}

func (h *hostView) Snapshot(context.Context, string) (hvrelay.Snapshot, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.snap, nil
}
func (h *hostView) Neighbors(context.Context) ([]hvrelay.Neighbor, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.snap.Neighbors, nil
}
func (*hostView) Resolve(context.Context, netip.Addr, netip.Addr) {}

// fakeGuest is an SSH server with a guest's shell: it knows the commands the install runs, writes files into a map, and records every
// command and every byte of standard input, so a test can say what traveled where.
type fakeGuest struct {
	t        *testing.T
	ln       net.Listener
	hostKey  ssh.Signer
	authKey  ssh.PublicKey
	password string

	uid        string // "0" for root
	sudoers    bool   // the account may use sudo
	sudoSecret string
	noPass     bool

	mu       sync.Mutex
	auths    int
	cmds     []string
	stdins   [][]byte
	files    map[string]string
	order    []string // "script", "timer", "token", "unit"
	removed  int
	banner   string
	failUnit bool
	dropOn   string // a command containing this ends the session with no exit status
	failCat  bool   // writing a file fails

	hasSystemd, hasAgent, hasCurl, hasWget bool
	hasPartial                             bool // part of the agents is there (the patch agent alone, a stopped service)
	reachStatus                            int
	reachHost                              string // when set, only a request to this host fails with reachStatus
	dialed                                 atomic.Int32
}

func newGuest(t *testing.T) *fakeGuest {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	g := &fakeGuest{t: t, ln: ln, hostKey: signer, password: hostPW, uid: "1000", sudoers: true, sudoSecret: sudoPW, files: map[string]string{},
		hasSystemd: true, hasCurl: true, banner: "SSH-2.0-OpenSSH_9.2p1 Debian-2+deb12u3"}
	t.Cleanup(func() { _ = ln.Close() })
	go g.serve()
	return g
}

// tune changes the guest's settings while its server may be running.
func (g *fakeGuest) tune(f func(*fakeGuest)) {
	g.mu.Lock()
	defer g.mu.Unlock()
	f(g)
}

func (g *fakeGuest) fingerprint() string { return ssh.FingerprintSHA256(g.hostKey.PublicKey()) }

func (g *fakeGuest) serve() {
	for {
		c, err := g.ln.Accept()
		if err != nil {
			return
		}
		go g.handle(c)
	}
}

func (g *fakeGuest) handle(c net.Conn) {
	g.mu.Lock()
	banner := g.banner
	g.mu.Unlock()
	cfg := &ssh.ServerConfig{
		ServerVersion: banner,
		PasswordCallback: func(m ssh.ConnMetadata, pw []byte) (*ssh.Permissions, error) {
			g.mu.Lock()
			g.auths++
			want := g.password
			g.mu.Unlock()
			if m.User() == userName && string(pw) == want && want != "" {
				return nil, nil
			}
			return nil, errors.New("denied")
		},
		PublicKeyCallback: func(m ssh.ConnMetadata, k ssh.PublicKey) (*ssh.Permissions, error) {
			g.mu.Lock()
			g.auths++
			want := g.authKey
			g.mu.Unlock()
			if want != nil && m.User() == userName && bytes.Equal(k.Marshal(), want.Marshal()) {
				return nil, nil
			}
			return nil, errors.New("denied")
		},
	}
	cfg.AddHostKey(g.hostKey)
	sc, chans, reqs, err := ssh.NewServerConn(c, cfg)
	if err != nil {
		_ = c.Close()
		return
	}
	go ssh.DiscardRequests(reqs)
	for nc := range chans {
		if nc.ChannelType() != "session" {
			_ = nc.Reject(ssh.UnknownChannelType, "no")
			continue
		}
		ch, creqs, err := nc.Accept()
		if err != nil {
			continue
		}
		go g.session(ch, creqs)
	}
	_ = sc.Close()
}

func (g *fakeGuest) session(ch ssh.Channel, reqs <-chan *ssh.Request) {
	defer ch.Close()
	for r := range reqs {
		if r.Type != "exec" {
			_ = r.Reply(false, nil)
			continue
		}
		var p struct{ Cmd string }
		if err := ssh.Unmarshal(r.Payload, &p); err != nil {
			_ = r.Reply(false, nil)
			continue
		}
		_ = r.Reply(true, nil)
		g.mu.Lock()
		drop := g.dropOn != "" && strings.Contains(p.Cmd, g.dropOn)
		g.mu.Unlock()
		if drop {
			return
		}
		stdin, _ := io.ReadAll(io.LimitReader(ch, 1<<20)) // the client's Stdin ends with EOF
		out, errOut, status := g.run(p.Cmd, stdin)
		_, _ = ch.Write([]byte(out))
		_, _ = ch.Stderr().Write([]byte(errOut))
		_, _ = ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{uint32(status)}))
		return
	}
}

// run is the guest's shell for the commands the package runs. Anything else fails the test.
func (g *fakeGuest) run(cmd string, stdin []byte) (string, string, int) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.cmds = append(g.cmds, cmd)
	g.stdins = append(g.stdins, append([]byte(nil), stdin...))
	switch {
	case cmd == "id -u":
		return g.uid + "\n", "", 0
	case cmd == "sudo -n true":
		if g.noPass && g.sudoers {
			return "", "", 0
		}
		return "", "sudo: a password is required\n", 1
	case strings.HasPrefix(cmd, "sudo -n "):
		if !g.noPass {
			return "", "sudo: a password is required\n", 1
		}
		return g.inner(strings.TrimPrefix(cmd, "sudo -n "), stdin)
	case strings.HasPrefix(cmd, "env LC_ALL=C sudo -k -S -p '' "):
		first, rest, _ := bytes.Cut(stdin, []byte("\n"))
		if string(first) != g.sudoSecret {
			return "", "sudo: 1 incorrect password attempt\n", 1
		}
		if !g.sudoers {
			return "", "hvtest is not in the sudoers file.\n", 1
		}
		return g.inner(strings.TrimPrefix(cmd, "env LC_ALL=C sudo -k -S -p '' "), rest)
	}
	return g.inner(cmd, stdin)
}

func status(ok bool) int {
	if ok {
		return 0
	}
	return 1
}

// inner runs a command as the user it was given to (root, after sudo).
func (g *fakeGuest) inner(cmd string, stdin []byte) (string, string, int) {
	switch {
	case cmd == "true":
		return "", "", 0
	case strings.HasPrefix(cmd, "test -d /run/systemd/system"):
		return "", "", status(g.hasSystemd)
	case strings.HasPrefix(cmd, "systemctl is-active --quiet easyrmm-agent.service"):
		return "", "", status(g.hasAgent)
	case strings.HasPrefix(cmd, "systemctl cat easyrmm-agent.service"):
		return "", "", status(g.hasAgent || g.hasPartial)
	case strings.HasPrefix(cmd, "command -v curl"):
		return "", "", status(g.hasCurl)
	case strings.HasPrefix(cmd, "command -v wget"):
		return "", "", status(g.hasWget)
	case strings.HasPrefix(cmd, "curl -sS -m 10"), strings.HasPrefix(cmd, "wget -q -T 10"):
		if g.reachStatus != 0 && (g.reachHost == "" || strings.Contains(cmd, g.reachHost)) {
			return "", "curl: (" + "7" + ") Failed to connect to " + userName + " " + sudoPW + "\n", g.reachStatus
		}
		return "", "", 0
	case strings.HasPrefix(cmd, "sh -c 'umask 077; cat > "):
		if g.failCat {
			return "", "no space left\n", 1
		}
		path := strings.TrimSuffix(strings.TrimPrefix(cmd, "sh -c 'umask 077; cat > "), "'")
		g.files[path] = string(stdin)
		switch {
		case strings.HasSuffix(path, ".sh"):
			g.order = append(g.order, "script")
		case strings.HasSuffix(path, ".tok"):
			g.order = append(g.order, "token")
		}
		return "", "", 0
	case strings.HasPrefix(cmd, "systemd-run --unit "):
		if strings.Contains(cmd, "-clean --on-active") {
			g.order = append(g.order, "timer")
			return "", "", 0
		}
		g.order = append(g.order, "unit")
		if g.failUnit {
			return "", "Failed to start transient service: " + hostPW + "\n", 1
		}
		return "Running as unit\n", "", 0
	case strings.HasPrefix(cmd, "rm -f "):
		for _, f := range strings.Fields(strings.TrimPrefix(cmd, "rm -f ")) {
			delete(g.files, f)
		}
		g.order = append(g.order, "rm")
		return "", "", 0
	case strings.HasPrefix(cmd, "sh -c 'n=0; for u in "):
		n := 0
		for f := range g.files {
			if strings.HasPrefix(f, "/run/easyrmm-install-"+installID[:8]) {
				delete(g.files, f)
				n++
			}
		}
		g.removed = n
		return "", "", 0
	}
	g.t.Errorf("the fake guest was asked to run an unknown command: %q", cmd)
	return "", "unknown command\n", 127
}

func (g *fakeGuest) snapshot() (cmds []string, stdins [][]byte, files map[string]string, order []string) {
	g.mu.Lock()
	defer g.mu.Unlock()
	files = map[string]string{}
	for k, v := range g.files {
		files[k] = v
	}
	return append([]string(nil), g.cmds...), append([][]byte(nil), g.stdins...), files, append([]string(nil), g.order...)
}

func (g *fakeGuest) authCount() int {
	g.mu.Lock()
	defer g.mu.Unlock()
	return g.auths
}

// remoteConn reports the guest's proven address as the connection's remote end, as the real connection would.
type remoteConn struct {
	net.Conn
	remote net.Addr
}

func (c remoteConn) RemoteAddr() net.Addr { return c.remote }

// manager builds a Manager whose dial goes to the in-process server whatever the proven address is, and counts the dials.
func (g *fakeGuest) manager(h *hostView, deny ...netip.Addr) (*Manager, *[]netip.AddrPort) {
	var mu sync.Mutex
	var dialed []netip.AddrPort
	m := NewManager(Config{
		Host:      h,
		DenyAddrs: func() []netip.Addr { return deny },
		DialTarget: func(ctx context.Context, _ netip.Addr, _ string, to netip.AddrPort) (net.Conn, error) {
			mu.Lock()
			dialed = append(dialed, to)
			mu.Unlock()
			g.dialed.Add(1)
			c, err := (&net.Dialer{}).DialContext(ctx, "tcp", g.ln.Addr().String())
			if err != nil {
				return nil, err
			}
			return remoteConn{Conn: c, remote: net.TCPAddrFromAddrPort(to)}, nil
		},
	})
	return m, &dialed
}

// result is a native result line, decoded.
type result struct {
	OK      bool
	Version int
	Data    json.RawMessage
	Code    string
	Message string
	raw     string
}

func parse(t *testing.T, line string) result {
	t.Helper()
	i := strings.Index(line, "{")
	if i < 0 {
		t.Fatalf("not a result line: %q", line)
	}
	var env struct {
		Ok      bool            `json:"ok"`
		Version int             `json:"version"`
		Data    json.RawMessage `json:"data"`
		Error   struct{ Code, Message string }
	}
	if err := json.Unmarshal([]byte(line[i:]), &env); err != nil {
		t.Fatalf("result line: %v: %q", err, line)
	}
	return result{OK: env.Ok, Version: env.Version, Data: env.Data, Code: env.Error.Code, Message: env.Error.Message, raw: line}
}

func params(t *testing.T, v any) []byte {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// preflightParams is a plain, valid preflight request as the server would send it (secrets as plain strings in JSON).
func preflightParams(g *fakeGuest, over map[string]any) []byte {
	m := map[string]any{"vmId": testVM, "serverUrl": serverURL, "sshAddress": guestAddr, "sshPort": 22, "sshHostKey": g.fingerprint(),
		"guestUser": userName, "guestPassword": hostPW, "sudoPassword": sudoPW}
	for k, v := range over {
		if v == nil {
			delete(m, k)
		} else {
			m[k] = v
		}
	}
	b, _ := json.Marshal(m)
	return b
}

func installParams(g *fakeGuest, over map[string]any) []byte {
	m := map[string]any{"vmId": testVM, "installId": installID, "serverUrl": serverURL, "sshAddress": guestAddr, "sshPort": 22, "sshHostKey": g.fingerprint(),
		"guestUser": userName, "guestPassword": hostPW, "sudoPassword": sudoPW, "token": tokenValue}
	for k, v := range over {
		if v == nil {
			delete(m, k)
		} else {
			m[k] = v
		}
	}
	b, _ := json.Marshal(m)
	return b
}

func pemOf(t *testing.T, passphrase string) (pemB64 string, pub ssh.PublicKey) {
	t.Helper()
	pubK, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	var blk *pem.Block
	if passphrase != "" {
		blk, err = ssh.MarshalPrivateKeyWithPassphrase(priv, "", []byte(passphrase))
	} else {
		blk, err = ssh.MarshalPrivateKey(priv, "")
	}
	if err != nil {
		t.Fatal(err)
	}
	sp, err := ssh.NewPublicKey(pubK)
	if err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(pem.EncodeToMemory(blk)), sp
}

func base64Decode(s string) (string, error) {
	b, err := base64.StdEncoding.DecodeString(s)
	return string(b), err
}

func mustJSON(v any) []byte {
	b, err := json.Marshal(v)
	if err != nil {
		panic(err)
	}
	return b
}

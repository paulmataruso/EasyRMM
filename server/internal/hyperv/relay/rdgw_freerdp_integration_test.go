//go:build integration

// The Remote Desktop gateway against a real RDP client and a real RDP server (ADR-0107, plan 14.3, package G7).
//
// FreeRDP 3 under Xvfb opens the generated, signed .rdp file through the server's TLS edge, with a test certificate authority.
// The server is the real one: the relay service on PostgreSQL, the gateway's edge, the broker. The agent is in this process: the
// real hvrelay.Manager, whose DialTarget is pointed at an xrdp container (or, for the pre-connection blob, at a stand-in for the
// Hyper-V port 2179). Nothing here runs unless EASYRMM_RDGW_E2E=1: it needs FreeRDP, Xvfb, xdotool and the container, which
// scripts/e2e/rdgw-e2e.sh starts, names and removes (the CI job rdgw-e2e.yml runs that script).
//
//	EASYRMM_RDGW_E2E=1            run these tests
//	EASYRMM_RDGW_XRDP             the xrdp container's host:port (default 127.0.0.1:13390)
//	EASYRMM_RDGW_XRDP_CONTAINER   its name, so its log can be read (default rdgwci-xrdp)
//	EASYRMM_RDGW_XRDP_USER / _PASS  its account (default ubuntu / ubuntu)
//	EASYRMM_RDGW_FREERDP          the client (default xfreerdp3)
//
//nolint:bodyclose
package relay

import (
	"bytes"
	"context"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
	"unicode/utf16"

	"github.com/coder/websocket"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/agent/hvrelay"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

func envOrE2E(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

// ---- the test certificate authority ----

type testCA struct {
	cert *x509.Certificate
	key  *ecdsa.PrivateKey
	pem  []byte
}

func newTestCA(t *testing.T) *testCA {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "EasyRMM test CA"}, NotBefore: time.Now().Add(-time.Hour),
		NotAfter: time.Now().Add(24 * time.Hour), IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign | x509.KeyUsageCRLSign}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	c, _ := x509.ParseCertificate(der)
	return &testCA{cert: c, key: key, pem: pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})}
}

// leaf issues the gateway's certificate for the name: it serves TLS and signs the .rdp file (the same certificate, as in production).
func (ca *testCA) leaf(t *testing.T, name string) (tls.Certificate, *x509.Certificate) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: name}, DNSNames: []string{name}, IPAddresses: []net.IP{net.ParseIP("127.0.0.1")},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(24 * time.Hour), KeyUsage: x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth, x509.ExtKeyUsageCodeSigning}}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, ca.cert, &key.PublicKey, ca.key)
	if err != nil {
		t.Fatal(err)
	}
	c, _ := x509.ParseCertificate(der)
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key, Leaf: c}, c
}

// ---- the in-process agent: the real Manager, fed the jobs the server starts ----

type e2eAgent struct {
	mgr *hvrelay.Manager
	n   *nenv
	log *syncBuffer

	mu      sync.Mutex
	results []string // the native handlers' answers, for a failed run's report
}

type rdpStandIn struct{ port int }

func (r rdpStandIn) Read() (hvrelay.RDPState, error) { return hvrelay.RDPState{Port: r.port}, nil }

// consoleHost is the host as Hyper-V would report it: the one VM, running. Nothing else of the host is read by a console relay.
type consoleHost struct{ vm string }

func (h consoleHost) Snapshot(context.Context, string) (hvrelay.Snapshot, error) {
	return hvrelay.Snapshot{VM: &hvrelay.VM{ID: h.vm, Name: "stand-in", State: "Running"}}, nil
}
func (consoleHost) Neighbors(context.Context) ([]hvrelay.Neighbor, error) { return nil, nil }
func (consoleHost) Resolve(context.Context, netip.Addr, netip.Addr)       {}

// startAgent runs the real Manager. target is where its DialTarget connects, whatever address the relay asks for: the xrdp
// container for a device's own Remote Desktop, a stand-in for the Hyper-V port for a console.
func (n *nenv) startAgent(t *testing.T, device uuid.UUID, vm, target string) *e2eAgent {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	a := &e2eAgent{n: n, log: &syncBuffer{}}
	_, portS, _ := net.SplitHostPort(target)
	port, _ := strconv.Atoi(portS)
	a.mgr = hvrelay.NewManager(ctx, hvrelay.Config{
		Host: consoleHost{vm: vm},
		Dial: func(ctx context.Context, sessionID string, token []byte) (hvrelay.Stream, error) {
			h := http.Header{}
			h.Set(hvaccess.AgentTokenHeader, string(token))
			ws, resp, err := websocket.Dial(ctx, n.wsURL("/agent/"+sessionID), &websocket.DialOptions{Subprotocols: []string{hvaccess.SubprotocolAgent}, HTTPHeader: h})
			closeBody(resp)
			if err != nil {
				return nil, err
			}
			ws.SetReadLimit(1 << 20)
			return &wsStream{c: ws}, nil
		},
		DialTarget: func(ctx context.Context, _ netip.Addr, _ string, _ netip.AddrPort) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "tcp", target)
		},
		RDP: rdpStandIn{port: port},
		Log: slog.New(slog.NewTextHandler(a.log, nil)),
	})
	n.mu.Lock()
	n.device = device
	n.mu.Unlock()
	handlers := map[string]func(context.Context, []byte) string{
		hvaccess.ActionRemoteRDPRelayOpen:  a.mgr.OpenRDPHandler(),
		hvaccess.ActionRemoteRDPRelayClose: a.mgr.CloseRDPHandler(),
		hvaccess.ActionRelayOpen:           a.mgr.OpenHandler(),
		hvaccess.ActionRelayClose:          a.mgr.CloseHandler(),
	}
	go func() {
		seen := 0
		for ctx.Err() == nil {
			n.jobs.mu.Lock()
			var next []startedJob
			if seen < len(n.jobs.starts) {
				next = append(next, n.jobs.starts[seen:]...)
				seen = len(n.jobs.starts)
			}
			n.jobs.mu.Unlock()
			for _, j := range next {
				if h := handlers[j.action]; h != nil {
					res := h(ctx, j.params)
					a.mu.Lock()
					a.results = append(a.results, j.action+": "+res)
					a.mu.Unlock()
				}
			}
			time.Sleep(20 * time.Millisecond)
		}
	}()
	return a
}

// ---- the server: the edge on TLS, a signed file ----

type e2eServer struct {
	n      *nenv
	ca     *testCA
	srv    *httptest.Server
	leaf   *x509.Certificate
	caFile string
	dir    string
}

// startTLSEdge serves the gateway's edge over TLS with a certificate of the test CA, names it in the file and signs the file with
// that certificate's key.
func (n *nenv) startTLSEdge(t *testing.T) *e2eServer {
	t.Helper()
	ca := newTestCA(t)
	cert, leaf := ca.leaf(t, "localhost")
	gw := n.svc.NewGateway(GatewayOptions{ClientAddr: func(*http.Request) netip.Addr { return n.ip }})
	srv := httptest.NewUnstartedServer(nil)
	srv.TLS = &tls.Config{Certificates: []tls.Certificate{cert}, NextProtos: []string{"http/1.1"}, MinVersion: tls.VersionTLS12}
	srv.Config.Handler = gw.Edge(func() string { return n.gateway }, http.NotFoundHandler())
	srv.StartTLS()
	t.Cleanup(srv.Close)
	_, port, _ := net.SplitHostPort(srv.Listener.Addr().String())
	n.gateway = "localhost:" + port
	n.svc.WithNative(NativeConfig{Modules: n.gate, Gateway: func(context.Context) (string, string) { return n.gateway, n.refuse },
		Files: NewFileBuilder(func(string) ([]*x509.Certificate, crypto.Signer, error) {
			return []*x509.Certificate{leaf}, cert.PrivateKey.(*ecdsa.PrivateKey), nil
		})})
	dir := t.TempDir()
	caFile := filepath.Join(dir, "test-ca.pem")
	if err := os.WriteFile(caFile, ca.pem, 0o600); err != nil {
		t.Fatal(err)
	}
	e := &e2eServer{n: n, ca: ca, srv: srv, leaf: leaf, caFile: caFile, dir: dir}
	e.trustGateway(t)
	return e
}

// trustGateway is the runner trusting the test CA: a TLS client whose only root is the CA connects to the edge by the gateway's
// name and gets the leaf, which is the certificate the file is signed with.
func (e *e2eServer) trustGateway(t *testing.T) {
	t.Helper()
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(e.ca.pem) {
		t.Fatal("the test CA does not load")
	}
	conn, err := tls.Dial("tcp", e.srv.Listener.Addr().String(), &tls.Config{RootCAs: pool, ServerName: "localhost", MinVersion: tls.VersionTLS12})
	if err != nil {
		t.Fatalf("the edge's certificate does not verify against the test CA: %v", err)
	}
	defer conn.Close()
	if got := conn.ConnectionState().PeerCertificates[0]; !got.Equal(e.leaf) {
		t.Fatal("the edge serves another certificate than the file is signed with")
	}
}

// pin is the "/cert" argument that accepts exactly the gateway's certificate and the target's, and nothing else.
func (e *e2eServer) pin(targetPEM string) string {
	sum := sha256.Sum256(e.leaf.Raw)
	arg := "/cert:deny,fingerprint:sha256:" + hex.EncodeToString(sum[:])
	if blk, _ := pem.Decode([]byte(targetPEM)); blk != nil {
		t := sha256.Sum256(blk.Bytes)
		arg += ",fingerprint:sha256:" + hex.EncodeToString(t[:])
	}
	return arg
}

// ---- the display, the client ----

type xvfb struct {
	display string
	fbfile  string
	cmd     *exec.Cmd
}

func startXvfb(t *testing.T) *xvfb {
	t.Helper()
	dir := t.TempDir()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("Xvfb", "-displayfd", "3", "-screen", "0", "1280x800x24", "-fbdir", dir, "-nolisten", "tcp")
	cmd.ExtraFiles = []*os.File{w}
	if err := cmd.Start(); err != nil {
		t.Fatalf("Xvfb: %v", err)
	}
	_ = w.Close()
	t.Cleanup(func() { _ = cmd.Process.Kill(); _ = cmd.Wait() })
	b := make([]byte, 16)
	_ = r.SetReadDeadline(time.Now().Add(15 * time.Second))
	n, err := r.Read(b)
	_ = r.Close()
	if err != nil || n == 0 {
		t.Fatalf("Xvfb gave no display number: %v", err)
	}
	return &xvfb{display: ":" + strings.TrimSpace(string(b[:n])), fbfile: filepath.Join(dir, "Xvfb_screen0"), cmd: cmd}
}

// screenshot reads the virtual screen (Xvfb keeps it in an XWD file) and says how many different colors it holds and what share of
// the pixels is not the most common one: a screen with a drawn desktop has many, a blank one has one.
func (x *xvfb) screenshot() (colors int, otherShare float64, err error) {
	b, err := os.ReadFile(x.fbfile)
	if err != nil {
		return 0, 0, err
	}
	if len(b) < 100 {
		return 0, 0, errors.New("short XWD header")
	}
	be := binary.BigEndian
	headerSize, width, height, bpp, bpl, ncolors := be.Uint32(b[0:]), be.Uint32(b[16:]), be.Uint32(b[20:]), be.Uint32(b[44:]), be.Uint32(b[48:]), be.Uint32(b[72:])
	if bpp != 32 {
		return 0, 0, fmt.Errorf("%d bits per pixel", bpp)
	}
	off := int(headerSize) + int(ncolors)*12
	if off+int(bpl)*int(height) > len(b) {
		return 0, 0, errors.New("short XWD data")
	}
	count := map[uint32]int{}
	total, top := 0, 0
	for y := 0; y < int(height); y++ {
		row := b[off+y*int(bpl):]
		for xx := 0; xx < int(width); xx++ {
			p := binary.LittleEndian.Uint32(row[xx*4:]) & 0xffffff
			count[p]++
			total++
			if count[p] > top {
				top = count[p]
			}
		}
	}
	return len(count), 1 - float64(top)/float64(total), nil
}

type freerdp struct {
	cmd  *exec.Cmd
	out  *syncBuffer
	done chan struct{}
	disp *xvfb
}

// startFreeRDP runs the client with a fresh home (its own certificate store), so a pinned or trusted-on-first-use certificate of an
// earlier run never counts. FreeRDP has no certificate authority store of its own (it trusts a pinned fingerprint, a first use, or
// nothing), so the test does the CA's part itself in trustGateway: the leaf must verify against the test CA for the gateway's name,
// and FreeRDP is given exactly that leaf's SHA-256 fingerprint with "/cert:deny": any other certificate ends the connection.
func startFreeRDP(t *testing.T, disp *xvfb, srv *e2eServer, args ...string) *freerdp {
	t.Helper()
	bin := envOrE2E("EASYRMM_RDGW_FREERDP", "xfreerdp3")
	home := t.TempDir()
	cmd := exec.Command(bin, args...)
	cmd.Env = append(os.Environ(), "DISPLAY="+disp.display, "HOME="+home, "XDG_CONFIG_HOME="+home, "SSL_CERT_FILE="+srv.caFile, "SSL_CERT_DIR="+filepath.Dir(srv.caFile))
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	out := &syncBuffer{}
	cmd.Stdout, cmd.Stderr = out, out
	if err := cmd.Start(); err != nil {
		t.Fatalf("%s: %v", bin, err)
	}
	f := &freerdp{cmd: cmd, out: out, done: make(chan struct{}), disp: disp}
	go func() { _ = cmd.Wait(); close(f.done) }()
	t.Cleanup(func() { f.stop(5 * time.Second) })
	return f
}

// stop asks the client to leave (it closes the gateway channel properly) and kills it if it does not.
func (f *freerdp) stop(wait time.Duration) {
	select {
	case <-f.done:
		return
	default:
	}
	_ = syscall.Kill(-f.cmd.Process.Pid, syscall.SIGTERM)
	select {
	case <-f.done:
	case <-time.After(wait):
		_ = syscall.Kill(-f.cmd.Process.Pid, syscall.SIGKILL)
		<-f.done
	}
}

func (f *freerdp) exited() bool {
	select {
	case <-f.done:
		return true
	default:
		return false
	}
}

// moveMouse sends the client real input: each move is a few dozen bytes to the target, which is how a session gets past 64 KiB.
func (x *xvfb) moveMouse(rounds int) {
	for i := range rounds {
		cmd := exec.Command("xdotool", "mousemove", strconv.Itoa(200+(i*7)%600), strconv.Itoa(150+(i*13)%400))
		cmd.Env = append(os.Environ(), "DISPLAY="+x.display)
		_ = cmd.Run()
	}
}

// waitFor polls until the condition holds or the time is up; it returns whether it held.
func waitFor(d time.Duration, cond func() bool) bool {
	end := time.Now().Add(d)
	for time.Now().Before(end) {
		if cond() {
			return true
		}
		time.Sleep(200 * time.Millisecond)
	}
	return cond()
}

func (n *nenv) bytesOf(id uuid.UUID) (in, out int64) {
	n.t.Helper()
	if err := n.db.ReadTx(n.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(n.ctx, `SELECT coalesce(bytes_in, 0), coalesce(bytes_out, 0) FROM hyperv_relay_sessions WHERE id = $1`, id).Scan(&in, &out)
	}); err != nil {
		n.t.Fatal(err)
	}
	return
}

func requireE2E(t *testing.T) {
	t.Helper()
	if os.Getenv("EASYRMM_RDGW_E2E") != "1" {
		t.Skip("set EASYRMM_RDGW_E2E=1 with FreeRDP 3, Xvfb, xdotool and the xrdp container of scripts/e2e/rdgw-e2e.sh")
	}
	for _, b := range []string{"Xvfb", "xdotool", envOrE2E("EASYRMM_RDGW_FREERDP", "xfreerdp3")} {
		if _, err := exec.LookPath(b); err != nil {
			t.Fatalf("%s is not installed", b)
		}
	}
}

// writeFile puts the file the server made on disk, byte for byte.
func (e *e2eServer) writeFile(t *testing.T, res *NativeResult) string {
	t.Helper()
	p := filepath.Join(e.dir, res.FileName)
	if err := os.WriteFile(p, rdpFileBytes(res), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func containerLog(name, path string) string {
	out, _ := exec.Command("docker", "exec", name, "cat", path).CombinedOutput()
	return string(out)
}

// Pass: the row is open; more than 64 KiB each way; xrdp logs the connection; the screenshot is not blank; and it closes with
// client_closed.
func TestRdgwFreeRDPToXrdp(t *testing.T) {
	requireE2E(t)
	xrdp := envOrE2E("EASYRMM_RDGW_XRDP", "127.0.0.1:13390")
	container := envOrE2E("EASYRMM_RDGW_XRDP_CONTAINER", "rdgwci-xrdp")
	n := newNative(t)
	srv := n.startTLSEdge(t)
	agent := n.startAgent(t, n.dev, n.vm, xrdp)
	res := n.mustMint(n.admin, n.dev)
	file := srv.writeFile(t, res)
	token := tokenOf(t, res)
	before := containerLog(container, "/var/log/xrdp.log")

	disp := startXvfb(t)
	fr := startFreeRDP(t, disp, srv, file, "/u:"+envOrE2E("EASYRMM_RDGW_XRDP_USER", "ubuntu"), "/p:"+envOrE2E("EASYRMM_RDGW_XRDP_PASS", "ubuntu"),
		"/size:1024x768", "/auto-reconnect-max-retries:0", srv.pin(containerLog(container, "/etc/xrdp/cert.pem")))
	report := func() string {
		agent.mu.Lock()
		defer agent.mu.Unlock()
		return fmt.Sprintf("FreeRDP:\n%s\nagent results: %v\nagent log:\n%s", strings.ReplaceAll(fr.out.String(), token, "<token>"), agent.results, agent.log.String())
	}

	if !waitFor(60*time.Second, func() bool { st, _ := n.rowState(res.SessionID); return st == "open" }) {
		t.Fatalf("the row never became open\n%s", report())
	}
	// A desktop is drawn (xrdp starts the session after the login: it takes a while), and input flows while we wait.
	var colors int
	var other float64
	drawn := waitFor(90*time.Second, func() bool {
		disp.moveMouse(40)
		var err error
		colors, other, err = disp.screenshot()
		return err == nil && colors >= 16 && other >= 0.05
	})
	if !drawn {
		t.Fatalf("the screenshot is blank (%d colors, %.1f%% not the main one)\n%s", colors, other*100, report())
	}
	// Input for a while, so that the session carries more than 64 KiB each way (the row's counters are written when it closes).
	for end := time.Now().Add(45 * time.Second); time.Now().Before(end) && !fr.exited(); {
		disp.moveMouse(100)
	}
	if fr.exited() {
		t.Fatalf("FreeRDP ended during the session\n%s", report())
	}
	if st, _ := n.rowState(res.SessionID); st != "open" {
		t.Fatalf("the row is %q during the session\n%s", st, report())
	}

	fr.stop(10 * time.Second)
	if got := n.waitClosedFor(res.SessionID, 30*time.Second); got != hvaccess.CloseClientClosed {
		t.Fatalf("closed as %q, want client_closed\n%s", got, report())
	}
	in, out := n.bytesOf(res.SessionID)
	if in <= 64<<10 || out <= 64<<10 {
		t.Errorf("bytes from the target %d, to it %d: want more than 64 KiB each way", in, out)
	}
	after := containerLog(container, "/var/log/xrdp.log")
	if !strings.Contains(strings.TrimPrefix(after, before), "connected client computer name") && !strings.Contains(strings.TrimPrefix(after, before), "login") {
		t.Errorf("xrdp's log shows no connection:\n%s", strings.TrimPrefix(after, before))
	}
	if n.count(hvaccess.AuditRdgwTunnelOpen) != 1 || n.count(hvaccess.AuditRemoteRDPNativeClose) != 1 {
		t.Errorf("audit rows: open %d, close %d", n.count(hvaccess.AuditRdgwTunnelOpen), n.count(hvaccess.AuditRemoteRDPNativeClose))
	}
	// The same file a second time meets a spent token and opens nothing.
	if _, err := n.redeem(token); err == nil {
		t.Error("a spent token redeemed")
	}
}

// The network between the client and the server is cut with a reset, as a lost network looks to the gateway. FreeRDP then
// reconnects with the same file by itself, into a session of its own.
func TestRdgwFreeRDPReconnect(t *testing.T) {
	requireE2E(t)
	xrdp := envOrE2E("EASYRMM_RDGW_XRDP", "127.0.0.1:13390")
	container := envOrE2E("EASYRMM_RDGW_XRDP_CONTAINER", "rdgwci-xrdp")
	n := newNative(t)
	srv := n.startTLSEdge(t)
	agent := n.startAgent(t, n.dev, n.vm, xrdp)
	network := newCuttableProxy(t, srv.srv.Listener.Addr().String())
	n.gateway = "localhost:" + network.port // the file names the proxy, which the client reaches the server through
	res := n.mustMint(n.admin, n.dev)
	file := srv.writeFile(t, res)
	disp := startXvfb(t)
	fr := startFreeRDP(t, disp, srv, file, "/u:"+envOrE2E("EASYRMM_RDGW_XRDP_USER", "ubuntu"), "/p:"+envOrE2E("EASYRMM_RDGW_XRDP_PASS", "ubuntu"),
		"/size:1024x768", "/auto-reconnect-max-retries:5", srv.pin(containerLog(container, "/etc/xrdp/cert.pem")))
	report := func() string {
		agent.mu.Lock()
		defer agent.mu.Unlock()
		return fmt.Sprintf("FreeRDP:\n%s\nagent results: %v\nagent log:\n%s", strings.ReplaceAll(fr.out.String(), tokenOf(t, res), "<token>"), agent.results, agent.log.String())
	}
	if !waitFor(60*time.Second, func() bool { st, _ := n.rowState(res.SessionID); return st == "open" }) {
		t.Fatalf("the row never became open\n%s", report())
	}
	network.cut()
	if got := n.waitClosedFor(res.SessionID, 30*time.Second); got != hvaccess.CloseClientLost {
		t.Fatalf("closed as %q, want client_lost\n%s", got, report())
	}
	var next uuid.UUID
	reopened := func() bool {
		for _, d := range n.auditDetails(hvaccess.AuditRdgwTunnelReconnect) {
			id, err := uuid.Parse(fmt.Sprint(d["sessionId"]))
			if err != nil {
				continue
			}
			next = id
			st, _ := n.rowState(id)
			return st == "open"
		}
		return false
	}
	if !waitFor(60*time.Second, reopened) {
		t.Fatalf("the client did not open a second session with the same file\n%s", report())
	}
	// Closing the app is deliberate: the file is spent.
	fr.stop(10 * time.Second)
	if got := n.waitClosedFor(next, 30*time.Second); got != hvaccess.CloseClientClosed {
		t.Fatalf("closed as %q, want client_closed\n%s", got, report())
	}
	_, err := n.redeem(tokenOf(t, res))
	denial(t, err, "used")
}

// cuttableProxy passes TCP to the server until it is cut: every connection is then reset on the server's side.
type cuttableProxy struct {
	port string

	mu    sync.Mutex
	conns []*net.TCPConn
}

func newCuttableProxy(t *testing.T, target string) *cuttableProxy {
	t.Helper()
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = l.Close() })
	_, port, _ := net.SplitHostPort(l.Addr().String())
	p := &cuttableProxy{port: port}
	go func() {
		for {
			client, err := l.Accept()
			if err != nil {
				return
			}
			server, err := net.Dial("tcp", target)
			if err != nil {
				_ = client.Close()
				continue
			}
			p.mu.Lock()
			p.conns = append(p.conns, server.(*net.TCPConn))
			p.mu.Unlock()
			go func() { _, _ = io.Copy(server, client); _ = server.Close() }()
			go func() { _, _ = io.Copy(client, server); _ = client.Close() }()
		}
	}()
	return p
}

func (p *cuttableProxy) cut() {
	p.mu.Lock()
	defer p.mu.Unlock()
	for _, c := range p.conns {
		_ = c.SetLinger(0) // a reset, not a close
		_ = c.Close()
	}
	p.conns = nil
}

// waitClosedFor is waitClosed with the caller's time.
func (e *env) waitClosedFor(id uuid.UUID, d time.Duration) string {
	e.t.Helper()
	var got string
	if !waitFor(d, func() bool {
		st, r := e.sessionRow(id)
		if st == "closed" && r != nil {
			got = *r
			return true
		}
		return false
	}) {
		e.t.Fatal("the session did not close")
	}
	return got
}

// ---- the pre-connection blob ----

// hyperVStandIn is a listener that takes the place of the Hyper-V port 2179: it keeps the first bytes it is sent.
type hyperVStandIn struct {
	ln   net.Listener
	mu   sync.Mutex
	got  []byte
	conn net.Conn
}

func newHyperVStandIn(t *testing.T) *hyperVStandIn {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	s := &hyperVStandIn{ln: ln}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			s.mu.Lock()
			s.conn = c
			s.mu.Unlock()
			go func() {
				buf := make([]byte, 4096)
				for {
					k, err := c.Read(buf)
					s.mu.Lock()
					s.got = append(s.got, buf[:k]...)
					s.mu.Unlock()
					if err != nil {
						return
					}
				}
			}()
		}
	}()
	return s
}

func (s *hyperVStandIn) received() []byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]byte(nil), s.got...)
}

func utf16le(s string) []byte {
	var b []byte
	for _, u := range utf16.Encode([]rune(s)) {
		b = binary.LittleEndian.AppendUint16(b, u)
	}
	return b
}

// FreeRDP's /vmconnect sends the pre-connection blob first, as Hyper-V's console client does. Behind the agent's guard the blob for
// the session's own VM passes to port 2179 whole; the blob of another VM closes the session with pcb_mismatch and sends nothing.
func TestRdgwPCBBehindTheAgentGuard(t *testing.T) {
	requireE2E(t)
	n := newNative(t)
	srv := n.startTLSEdge(t)
	disp := startXvfb(t)
	other := uuid.NewString()

	run := func(t *testing.T, vm string) (*NativeResult, *hyperVStandIn, string) {
		stand := newHyperVStandIn(t)
		agent := n.startAgent(t, n.host, n.vm, stand.ln.Addr().String())
		n.resetLimit()
		res, err := n.svc.Download(n.ctx, n.admin.caller, DownloadInput{Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindConsole})
		if err != nil {
			t.Fatal(err)
		}
		file := srv.writeFile(t, res)
		fr := startFreeRDP(t, disp, srv, file, "/vmconnect:"+vm, "/u:test", "/p:test", "/sec:nla", "/auto-reconnect-max-retries:0", srv.pin(""))
		defer fr.stop(5 * time.Second)
		report := func() string {
			agent.mu.Lock()
			defer agent.mu.Unlock()
			return fmt.Sprintf("FreeRDP:\n%s\nagent results: %v\nagent log:\n%s", strings.ReplaceAll(fr.out.String(), tokenOf(t, res), "<token>"), agent.results, agent.log.String())
		}
		if vm == n.vm {
			if !waitFor(40*time.Second, func() bool { return len(stand.received()) > 0 }) {
				t.Fatalf("the blob of the session's own VM never reached the port\n%s", report())
			}
			if st, _ := n.rowState(res.SessionID); st != "open" {
				t.Errorf("the row is %q", st)
			}
			fr.stop(10 * time.Second)
			return res, stand, n.waitClosedFor(res.SessionID, 30*time.Second)
		}
		got := n.waitClosedFor(res.SessionID, 40*time.Second)
		return res, stand, got
	}

	t.Run("the right ID passes", func(t *testing.T) {
		_, stand, closed := run(t, n.vm)
		blob := stand.received()
		if !bytes.Contains(blob, utf16le(n.vm)) {
			t.Errorf("port 2179 got %d bytes without the VM's ID", len(blob))
		}
		if closed != hvaccess.CloseClientClosed {
			t.Errorf("closed as %q", closed)
		}
	})
	t.Run("a wrong ID is pcb_mismatch", func(t *testing.T) {
		_, stand, closed := run(t, other)
		if closed != hvaccess.ClosePCBMismatch {
			t.Errorf("closed as %q, want %s", closed, hvaccess.ClosePCBMismatch)
		}
		if got := stand.received(); len(got) != 0 {
			t.Errorf("%d bytes reached port 2179 behind a mismatched blob", len(got))
		}
	})
}

// rdpFileBytes is the file as the operator's browser saves it: UTF-16LE with a byte order mark, byte for byte.
func rdpFileBytes(res *NativeResult) []byte { return res.RDPFile }

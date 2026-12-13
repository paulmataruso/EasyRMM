package relay

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"
	"golang.org/x/time/rate"

	"github.com/paulmataruso/easyrmm/internal/guacproto"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

func TestNormGUID(t *testing.T) {
	id := "0a1b2c3d-1111-4222-8333-444455556666"
	for in, ok := range map[string]bool{id: true, "{" + id + "}": true, strings.ToUpper(id): true, " " + id + " ": true,
		"": false, "web-1": false, strings.ReplaceAll(id, "-", ""): false, "urn:uuid:" + id: false, "{" + id: false, id + "x": false} {
		got, good := normGUID(in)
		if good != ok || (ok && got != id) {
			t.Errorf("%q: %q %v", in, got, good)
		}
	}
}

func TestStateRefusal(t *testing.T) {
	for state, ok := range map[string]bool{"running": true, "running_critical": true, "paused": true, "off": false, "saved": false, "starting": false,
		"stopping": false, "saving": false, "resuming": false, "reset": false, "": false, "unheard_of": false} {
		code, good := stateRefusal(state)
		if good != ok || (!ok && code != "vm_not_running") || (ok && code != "") {
			t.Errorf("%q: %q %v", state, code, good)
		}
	}
	if pascal("running_critical") != "RunningCritical" || pascal("a b-c") != "ABC" {
		t.Error("pascal")
	}
}

func TestCleanText(t *testing.T) {
	if got := cleanText("a\x00b\nc\x7fd", 10); got != "abcd" {
		t.Errorf("%q", got)
	}
	if got := cleanText(strings.Repeat("é", 300), 256); len([]rune(got)) != 256 {
		t.Errorf("length %d", len([]rune(got)))
	}
}

func TestParseGuestAddress(t *testing.T) {
	for _, ok := range []string{"10.77.0.11", "192.168.1.5", "2001:db8::5", " 172.16.0.9 ", "169.254.1.1"} {
		if _, err := ParseGuestAddress(ok); err != nil {
			t.Errorf("%q: %v", ok, err)
		}
	}
	// An IPv4-mapped form is unmapped before the checks: a mapped loopback is a loopback.
	for _, bad := range []string{"", "host", "127.0.0.1", "127.9.9.9", "::1", "::ffff:127.0.0.1", "0.0.0.0", "0.5.5.5", "::", "224.1.1.1", "ff02::1", "255.255.255.255",
		"169.254.169.254", "fd00:ec2::254", "::ffff:169.254.169.254", "64:ff9b::1.2.3.4", "2002::1", "fe80::1%2", "1.2.3.4/24", "::ffff:10.0.0.1x"} {
		if _, err := ParseGuestAddress(bad); err == nil {
			t.Errorf("%q was accepted", bad)
		}
	}
	if a, _ := ParseGuestAddress("::ffff:10.0.0.1"); a.String() != "10.0.0.1" {
		t.Errorf("a mapped address is unmapped: %v", a)
	}
}

func TestValidatePassword(t *testing.T) {
	if !validPassword([]byte("pässword")) || validPassword([]byte("a\x00")) {
		t.Error("passwords")
	}
	if !validText("CORP") || validText("a\nb") || validText("\x7f") {
		t.Error("text")
	}
}

func TestSecretsAndRefusal(t *testing.T) {
	var in OpenInput
	body := `{"kind":"console","credential":{"username":"a","password":"p\"w\\d"},"size":{"width":800,"height":600},"dpi":96}`
	if err := json.Unmarshal([]byte(body), &in); err != nil || string(in.Credential.Password) != `p"w\d` || in.Size.Width != 800 {
		t.Fatalf("decode: %v %+v", err, in)
	}
	if fmt.Sprint(in.Credential.Password) != "***" || fmt.Sprintf("%#v", in.Credential.Password) != "***" {
		t.Error("a secret prints as ***")
	}
	out, _ := json.Marshal(in)
	if strings.Contains(string(out), "p\\\"w") {
		t.Errorf("a secret marshaled: %s", out)
	}
	var ae *apperr.Error
	if !errors.As(Refusal("vm_busy"), &ae) || ae.Code != "vm_busy" {
		t.Error("vm_busy")
	}
	if !errors.As(Refusal("vm_not_running"), &ae) || !strings.Contains(ae.Message, "not running") {
		t.Errorf("the contract's sentence: %v", ae)
	}
	if !errors.As(Refusal("no_such_code"), &ae) || ae.Code != "no_such_code" {
		t.Error("an unknown code is still a conflict")
	}
	id := uuid.New()
	if StreamPath(id) != "/api/v1/hyperv/relay/"+id.String()+"/stream" {
		t.Error("stream path")
	}
}

func TestPortRange(t *testing.T) {
	for in, ok := range map[string]bool{"45000-45999": true, "1024-1039": true, "1024-1038": false, "1023-2000": false, "2000-1000": false, "a-b": false, "5": false, "1-": false, "-5": false, "2000-70000": false} {
		if _, _, err := portRange(in); (err == nil) != ok {
			t.Errorf("%q: %v", in, err)
		}
	}
}

func TestHashAndSecret(t *testing.T) {
	a, ha, err := newSecret()
	b, _, _ := newSecret()
	if err != nil || a == b || len(a) != 43 || !bytes.Equal(ha, hashText(a)) || len(ha) != 32 {
		t.Errorf("secrets %q %q", a, b)
	}
}

func TestMapGuacdError(t *testing.T) {
	for _, c := range []struct {
		kind, msg string
		status    int
		want      string
	}{
		{"console", "Authentication failure", 769, "host_auth_failed"}, {"console", "x", 523, "host_auth_failed"},
		{"console", "Security negotiation failed", 769, "vm_not_running"}, {"console", "x", 519, "no_host_path"},
		{"guest_rdp", "Authentication failure", 769, "guest_auth_failed"}, {"guest_rdp", "x", 523, "guest_auth_failed"},
		{"guest_rdp", "x", 769, "not_rdp"}, {"guest_rdp", "x", 519, "not_rdp"}, {"console", "x", 1, "agent_stream_closed"},
	} {
		if got := mapGuacdError(c.kind, &guacproto.GuacdError{Message: c.msg, Status: c.status}); got != c.want {
			t.Errorf("%+v: %s", c, got)
		}
	}
	if agentReason("idle") != "idle" || agentReason("target_changed") != "target_changed" || agentReason("zzz") != "agent_stream_closed" {
		t.Error("agent reasons")
	}
	if wsCode("idle") != 4002 || wsCode("not_a_reason") != websocket.StatusPolicyViolation {
		t.Error("ws codes")
	}
}

func TestNewNeedsEveryDependency(t *testing.T) {
	if _, err := New(nil, nil, nil, nil, nil, Config{}, nil); err == nil {
		t.Error("a service with no dependencies")
	}
	if (&Service{}).Available() {
		t.Error("no guacd, no console")
	}
}

// The one-shot listener takes one connection from guacd's own address, drops the rest, and is closed at once.
func TestAcceptOne(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	peer := netip.MustParseAddr("127.0.0.1")
	got := make(chan net.Conn, 1)
	go func() { got <- acceptOne(context.Background(), ln, peer, 5*time.Second) }()
	// A connection from another address is dropped and does not use up the accept.
	d := net.Dialer{LocalAddr: &net.TCPAddr{IP: net.ParseIP("127.0.0.2")}}
	if c, err := d.Dial("tcp", ln.Addr().String()); err == nil {
		_ = c.SetReadDeadline(time.Now().Add(2 * time.Second))
		if _, err := c.Read(make([]byte, 1)); err == nil {
			t.Error("an intruder was kept")
		}
		_ = c.Close()
	}
	c, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if recvWithinT(t, got) == nil {
		t.Fatal("guacd's connection was not accepted")
	}
	// The listener is closed: a second connection finds no door.
	time.Sleep(50 * time.Millisecond)
	if c2, err := net.DialTimeout("tcp", ln.Addr().String(), time.Second); err == nil {
		_ = c2.Close()
		t.Error("the listener stayed open")
	}
	// Nothing comes: it gives up and closes.
	ln2, _ := net.Listen("tcp", "127.0.0.1:0")
	if acceptOne(context.Background(), ln2, peer, 100*time.Millisecond) != nil {
		t.Error("a connection from nowhere")
	}
	if _, err := net.DialTimeout("tcp", ln2.Addr().String(), time.Second); err == nil {
		t.Error("the listener stayed open after the wait")
	}
	// A canceled context stops the wait.
	ln3, _ := net.Listen("tcp", "127.0.0.1:0")
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan net.Conn, 1)
	go func() { done <- acceptOne(ctx, ln3, netip.Addr{}, time.Minute) }()
	cancel()
	if recvWithinT(t, done) != nil {
		t.Error("a connection after cancel")
	}
}

func recvWithinT[T any](t *testing.T, ch <-chan T) T {
	t.Helper()
	select {
	case v := <-ch:
		return v
	case <-time.After(5 * time.Second):
		t.Fatal("timed out")
		panic("unreachable")
	}
}

func TestListenOnceBindsOnlyTheGateway(t *testing.T) {
	s := &Service{cfg: Config{Guacd: Guacd{Gateway: netip.MustParseAddr("127.0.0.1")}}}
	ln, port, err := s.listenOnce("47000-47100")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	if port < 47000 || port > 47100 || ln.Addr().String() != fmt.Sprintf("127.0.0.1:%d", port) {
		t.Errorf("%v %d", ln.Addr(), port)
	}
	// A bad range falls back to the default.
	ln2, p2, err := s.listenOnce("nonsense")
	if err != nil {
		t.Fatal(err)
	}
	ln2.Close()
	if p2 < 45000 || p2 > 45999 {
		t.Errorf("fallback port %d", p2)
	}
	// A gateway nobody owns cannot be listened on.
	bad := &Service{cfg: Config{Guacd: Guacd{Gateway: netip.MustParseAddr("203.0.113.77")}}}
	if _, _, err := bad.listenOnce("47000-47100"); err == nil {
		t.Error("listened on an address the host does not own")
	}
}

// The credentials are zeroed when their time runs out, and a session already closed never holds them.
func TestCredentialsAreZeroedAfterTheirTime(t *testing.T) {
	s := &Service{live: map[uuid.UUID]*live{}, now: time.Now}
	row := &Session{ID: uuid.New()}
	l := s.register(row, "h", uuid.New(), false, 0, 0, 0)
	if l.width != 1024 || l.height != 768 || l.dpi != 96 {
		t.Errorf("defaults %d %d %d", l.width, l.height, l.dpi)
	}
	pw := hvaccess.Secret("pw-in-memory")
	l.hold(&heldCreds{username: "u", password: pw}, 30*time.Millisecond)
	l2 := s.register(&Session{ID: uuid.New()}, "h", uuid.New(), false, 0, 0, 0)
	pw1 := hvaccess.Secret("taken")
	l2.hold(&heldCreds{password: pw1}, 30*time.Millisecond)
	if l2.takeCreds() == nil {
		t.Fatal("held")
	}
	time.Sleep(100 * time.Millisecond)
	if string(pw1) != "taken" {
		t.Error("credentials in use were zeroed under the handshake")
	}
	l2.dropCreds()
	if !bytesAllZero(pw1) {
		t.Error("dropCreds zeroes")
	}
	time.Sleep(200 * time.Millisecond)
	if l.takeCreds() != nil || !bytesAllZero(pw) {
		t.Errorf("not zeroed after the hold: %q", pw)
	}
	pw2 := hvaccess.Secret("second")
	l.closed = true
	l.hold(&heldCreds{password: pw2}, time.Minute)
	if !bytesAllZero(pw2) {
		t.Error("a closed session kept a credential")
	}
}

func bytesAllZero(b []byte) bool {
	for _, x := range b {
		if x != 0 {
			return false
		}
	}
	return true
}

// A viewer that lets more than 1 MiB pile up is cut off with slow_viewer; a full queue is too.
func TestSlowViewerIsCutOff(t *testing.T) {
	s := &Service{live: map[uuid.UUID]*live{}, now: time.Now, log: nil}
	ended := make(chan string, 2)
	l := s.register(&Session{ID: uuid.New()}, "h", uuid.New(), false, 0, 0, 0)
	l.closed = true // end() would reach the database; mark closed so only the decision is tested
	q := &toBrowser{ch: make(chan []byte, 2)}
	if !l.send(q, make([]byte, 1000)) {
		t.Error("a small message")
	}
	if l.send(q, make([]byte, hvaccess.LimitViewerQueueBytes)) {
		t.Error("over 1 MiB was queued")
	}
	q2 := &toBrowser{ch: make(chan []byte, 1)}
	l.send(q2, []byte("a"))
	if l.send(q2, []byte("b")) {
		t.Error("a full queue accepted another")
	}
	_ = ended
}

func TestWaitN(t *testing.T) {
	lim := rate.NewLimiter(1000, 100)
	start := time.Now()
	if err := waitN(context.Background(), lim, 250); err != nil {
		t.Fatal(err)
	}
	if time.Since(start) > time.Second {
		t.Error("slow")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := waitN(ctx, rate.NewLimiter(1, 1), 50); err == nil {
		t.Error("a canceled wait")
	}
	if err := waitN(context.Background(), lim, 0); err != nil {
		t.Error(err)
	}
}

func TestGuacParams(t *testing.T) {
	l := &live{width: 800, height: 600, dpi: 96, sess: Session{Kind: hvaccess.KindConsole, VMID: "vm"}}
	pw := hvaccess.Secret("pw")
	p, req := l.guacParams(&heldCreds{username: "u", domain: "D", password: pw}, "172.31.254.1", 45001)
	if string(p["security"]) != "vmconnect" || string(p["preconnection-blob"]) != "vm" || string(p["hostname"]) != "172.31.254.1" || string(p["port"]) != "45001" ||
		string(p["enable-drive"]) != "false" || string(p["enable-printing"]) != "false" || string(p["enable-sftp"]) != "false" || string(p["disable-audio"]) != "true" ||
		string(p["disable-copy"]) != "true" || string(p["ignore-cert"]) != "true" {
		t.Errorf("console params %q", p)
	}
	// The password is the Secret's own bytes: zeroing it zeroes what guacproto sends.
	pw.Zero()
	if !bytesAllZero(p["password"]) {
		t.Error("the password was copied")
	}
	if !contains(req, "preconnection-blob") || !contains(req, "security") {
		t.Errorf("required %v", req)
	}
	l.sess.Kind, l.clipboard = hvaccess.KindGuestRDP, true
	p, req = l.guacParams(&heldCreds{password: hvaccess.Secret("x")}, "h", 1)
	if string(p["security"]) != "any" || p["preconnection-blob"] != nil || string(p["disable-copy"]) != "false" || contains(req, "preconnection-blob") {
		t.Errorf("guest params %q", p)
	}
}

// The console's basic session is the VM ID alone; the enhanced one adds the contract's one suffix and sets no resize method
// (display-update does not resize a vmconnect session). A guest RDP session keeps display-update, which does resize.
func TestGuacParamsEnhancedAndBasic(t *testing.T) {
	const vm = "8cbfa836-9d48-45a7-a280-dac6cfffcba2"
	l := &live{width: 1600, height: 900, dpi: 96, sess: Session{Kind: hvaccess.KindConsole, VMID: vm}}
	p, _ := l.guacParams(&heldCreds{password: hvaccess.Secret("x")}, "h", 1)
	if string(p["preconnection-blob"]) != vm || p["resize-method"] != nil {
		t.Errorf("basic console: blob %q resize %q", p["preconnection-blob"], p["resize-method"])
	}
	l.enhanced = true
	p, _ = l.guacParams(&heldCreds{password: hvaccess.Secret("x")}, "h", 1)
	if string(p["preconnection-blob"]) != vm+";EnhancedMode=1" || p["resize-method"] != nil || string(p["width"]) != "1600" || string(p["height"]) != "900" {
		t.Errorf("enhanced console: blob %q resize %q size %sx%s", p["preconnection-blob"], p["resize-method"], p["width"], p["height"])
	}
	// The agent accepts exactly this string (and only when its enhanced option is built).
	if hvaccess.PCBEnhancedSuffix != ";EnhancedMode=1" {
		t.Errorf("suffix %q", hvaccess.PCBEnhancedSuffix)
	}
	l.sess.Kind, l.enhanced = hvaccess.KindGuestRDP, true
	p, _ = l.guacParams(&heldCreds{password: hvaccess.Secret("x")}, "h", 1)
	if p["preconnection-blob"] != nil || string(p["resize-method"]) != "display-update" {
		t.Errorf("guest session: blob %q resize %q", p["preconnection-blob"], p["resize-method"])
	}
}

func contains(s []string, v string) bool {
	for _, x := range s {
		if x == v {
			return true
		}
	}
	return false
}

func TestRelayOpenResultIgnoresSuccess(t *testing.T) {
	s := &Service{live: map[uuid.UUID]*live{}}
	s.RelayOpenResult(context.Background(), uuid.New(), true, "")
	s.RelayOpenResult(context.Background(), uuid.New(), false, "")
}

// Package hvssh is the Hyper-V host agent's end of the one-click agent install into a Linux virtual machine (ADR-0104, plan
// section 7.3): the host's agent opens SSH to the guest, checks it, and starts the real install.sh flow in it.
//
// The rules it keeps:
//   - The address is proven first, by the same code as a remote-desktop relay (agent/hvrelay): the address must belong to this
//     VM, and the host's own, loopback, metadata and the server's addresses are refused. There is no name resolution anywhere in
//     this package (a test fails the build if one appears): the only dial is a literal address and port that passed the proof.
//   - The host key is pinned. The operator confirmed a fingerprint (the probe showed it); a different key at install time is
//     host_key_changed and no credential has been sent, since the key is checked before authentication starts.
//   - A password, a key, the sudo password and the token travel only as SSH data: never on a command line (sudo reads its
//     password from standard input). The token reaches the guest as a mode-0600 file in /run (tmpfs), written last, which the
//     installer deletes first.
//   - Every text that leaves the agent is a fixed sentence of the contract, never a library's message, and the log carries
//     only values that went through the scrubber.
package hvssh

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode"

	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/agent/hvrelay"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// Native action names: the winmod catalog's Native field and the job's Script.
const (
	NativeProbe     = "hyperv." + hvaccess.ActionVMAgentSSHProbe
	NativePreflight = "hyperv." + hvaccess.ActionVMAgentSSHPreflight
	NativeInstall   = "hyperv." + hvaccess.ActionVMAgentInstallSSHStart
	NativeCleanup   = "hyperv." + hvaccess.ActionVMAgentSSHCleanup
	// ResultVersion is the version the result line carries.
	ResultVersion = 1
	// DefaultPort is the SSH port used when the operator typed none.
	DefaultPort = 22
)

// The time each part of a connection may take, and the most operations at once.
const (
	handshakeWait = 20 * time.Second
	commandWait   = 60 * time.Second
	probeWait     = 45 * time.Second
	checkWait     = 120 * time.Second
	installWait   = 150 * time.Second
	maxParallel   = 4
	maxOutput     = 64 << 10
	maxBanner     = 80
)

var (
	guidPattern    = regexp.MustCompile(`^\{?[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}?$`)
	installPattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
	hostKeyPattern = regexp.MustCompile(`^SHA256:[A-Za-z0-9+/]{43}$`)
	urlPattern     = regexp.MustCompile(`^https://[A-Za-z0-9.\-\[\]:]{1,253}$`)
	curlPinPattern = regexp.MustCompile(`^sha256//[A-Za-z0-9+/]{43}=$`)
)

// Config wires a Manager.
type Config struct {
	Host hvrelay.HostView
	// DenyAddrs are the server's addresses (the agent's own connection to it): never a guest target.
	DenyAddrs func() []netip.Addr
	Log       *slog.Logger
	// DialTarget dials a literal address and port, optionally from a local address. The default is hvrelay.DialLiteral; tests replace it.
	DialTarget func(ctx context.Context, local netip.Addr, zone string, to netip.AddrPort) (net.Conn, error)
}

// Manager runs the SSH actions. It keeps no state on disk and no connection after an action ends.
type Manager struct {
	cfg  Config
	slot chan struct{}
}

// NewManager makes a Manager.
func NewManager(cfg Config) *Manager {
	if cfg.Log == nil {
		cfg.Log = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	if cfg.DialTarget == nil {
		cfg.DialTarget = hvrelay.DialLiteral
	}
	if cfg.DenyAddrs == nil {
		cfg.DenyAddrs = func() []netip.Addr { return nil }
	}
	return &Manager{cfg: cfg, slot: make(chan struct{}, maxParallel)}
}

// Handlers are the native handlers by action name.
func (m *Manager) Handlers() map[string]func(ctx context.Context, params []byte) string {
	return map[string]func(ctx context.Context, params []byte) string{
		NativeProbe:     m.ProbeHandler,
		NativePreflight: m.PreflightHandler,
		NativeInstall:   m.InstallHandler,
		NativeCleanup:   m.CleanupHandler,
	}
}

func refuse(code string) *hvrelay.Refusal { return &hvrelay.Refusal{Code: code} }

// fail is a result line that refuses with a code and its fixed sentence.
func fail(ref *hvrelay.Refusal) string {
	return agentproto.NativeResult(ResultVersion, nil, ref.Code, ref.Message())
}

func ok(data any) string { return agentproto.NativeResult(ResultVersion, data, "", "") }

// decode reads job parameters strictly.
func decode(params []byte, v any) bool {
	dec := json.NewDecoder(bytes.NewReader(params))
	dec.DisallowUnknownFields()
	return dec.Decode(v) == nil && !dec.More()
}

// acquire takes one of the agent's SSH slots.
func (m *Manager) acquire(ctx context.Context) bool {
	select {
	case m.slot <- struct{}{}:
		return true
	case <-ctx.Done():
		return false
	}
}

func (m *Manager) release() { <-m.slot }

// target is where an action goes: the VM, the guest's address and the port.
type target struct {
	VMID    string
	Address string
	Port    int
}

func checkTarget(vm, addr string, port int) (target, *hvrelay.Refusal) {
	if !guidPattern.MatchString(vm) {
		return target{}, refuse("bad_params")
	}
	if port == 0 {
		port = DefaultPort
	}
	return target{VMID: strings.Trim(vm, "{}"), Address: addr, Port: port}, nil
}

// creds are the guest account's secrets.
type creds struct {
	User       string
	Password   hvaccess.Secret
	Key        hvaccess.Secret // base64 of the PEM: a parameter holds no line break
	Passphrase hvaccess.Secret
	Sudo       hvaccess.Secret
}

func (c creds) zero() {
	c.Password.Zero()
	c.Key.Zero()
	c.Passphrase.Zero()
	c.Sudo.Zero()
}

func (c creds) valid() bool {
	if c.User == "" || len(c.User) > 255 || strings.IndexFunc(c.User, unicode.IsControl) >= 0 {
		return false
	}
	return len(c.Password) > 0 || len(c.Key) > 0
}

// scrubber takes every secret of an action out of a text before it can reach a log line.
type scrubber struct{ words []string }

func newScrubber(user string, secrets ...[]byte) *scrubber {
	s := &scrubber{}
	s.add(user)
	for _, b := range secrets {
		s.add(string(b))
		if dec, err := base64.StdEncoding.DecodeString(string(b)); err == nil && len(dec) > 0 {
			s.add(string(dec)) // a key is sent as base64 of its PEM: the PEM is a secret too
			for _, line := range strings.Split(string(dec), "\n") {
				s.add(strings.TrimSpace(line))
			}
		}
	}
	return s
}

func (s *scrubber) add(w string) {
	if w != "" {
		s.words = append(s.words, w)
	}
}

// text replaces every secret in t with ***, the longest first.
func (s *scrubber) text(t string) string {
	words := append([]string(nil), s.words...)
	for i := range words {
		for j := i + 1; j < len(words); j++ {
			if len(words[j]) > len(words[i]) {
				words[i], words[j] = words[j], words[i]
			}
		}
	}
	for _, w := range words {
		t = strings.ReplaceAll(t, w, "***")
	}
	return t
}

// hello is what the handshake showed before authentication.
type hello struct {
	seen    bool   // a host key was offered
	changed bool   // it was not the pinned one
	finger  string // its fingerprint
	banner  string
}

var errProbeDone = errors.New("the key was read")

// peekConn remembers the first line the server sends, its version banner.
type peekConn struct {
	net.Conn
	mu    sync.Mutex
	first []byte
	done  bool
}

func (p *peekConn) Read(b []byte) (int, error) {
	n, err := p.Conn.Read(b)
	p.mu.Lock()
	for i := 0; i < n && !p.done; i++ {
		if b[i] == '\n' || len(p.first) >= 255 {
			p.done = true
			break
		}
		p.first = append(p.first, b[i])
	}
	p.mu.Unlock()
	return n, err
}

func (p *peekConn) line() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return string(p.first)
}

// cleanText cuts guest text and keeps printable ASCII only.
func cleanText(s string, limit int) string {
	var b strings.Builder
	for _, r := range s {
		if r >= 0x20 && r < 0x7f {
			b.WriteRune(r)
		}
		if b.Len() >= limit {
			break
		}
	}
	return strings.TrimSpace(b.String())
}

// authorize proves the target and returns the proof and the port. Nothing is connected here.
func (m *Manager) authorize(ctx context.Context, t target) (hvrelay.Proof, *hvrelay.Refusal) {
	if !hvrelay.ValidPort(t.Port) {
		return hvrelay.Proof{}, refuse("target_not_vm_address")
	}
	req := hvrelay.Request{Kind: hvaccess.KindGuestRDP, VMID: t.VMID, Address: t.Address, Port: t.Port, Deny: m.cfg.DenyAddrs()}
	return hvrelay.AuthorizeGuest(ctx, m.cfg.Host, req, true)
}

// connect proves the address, dials it, re-proves it, and runs the SSH handshake. With an empty pin it stops after the host key
// is offered (the probe), sending nothing. With a pin, the key must match before any credential is sent.
func (m *Manager) connect(ctx context.Context, t target, pin, user string, methods []ssh.AuthMethod) (*ssh.Client, hello, hvrelay.Proof, *hvrelay.Refusal) {
	var h hello
	proof, ref := m.authorize(ctx, t)
	if ref != nil {
		return nil, h, proof, ref
	}
	to := netip.AddrPortFrom(proof.Addr, uint16(t.Port)) //nolint:gosec // 1..65535, checked
	dctx, cancel := context.WithTimeout(ctx, handshakeWait)
	conn, err := m.cfg.DialTarget(dctx, proof.Source, proof.Zone, to)
	cancel()
	if err != nil {
		return nil, h, proof, refuse("ssh_unreachable")
	}
	closeOnDone(ctx, conn)
	if ra, okAddr := hvrelay.AddrOf(conn.RemoteAddr()); !okAddr {
		_ = conn.Close()
		return nil, h, proof, refuse("target_changed")
	} else if ref := hvrelay.Recheck(ctx, m.cfg.Host, proof, ra); ref != nil {
		_ = conn.Close()
		return nil, h, proof, ref
	}
	pc := &peekConn{Conn: conn}
	_ = conn.SetDeadline(time.Now().Add(handshakeWait))
	cfg := &ssh.ClientConfig{
		User: user,
		Auth: methods,
		HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
			h.seen, h.finger = true, ssh.FingerprintSHA256(key)
			if pin == "" {
				return errProbeDone
			}
			if h.finger != pin {
				h.changed = true
				return errors.New("host key changed")
			}
			return nil
		},
		// Every host key type the library knows is accepted: the pin is what decides.
		ClientVersion: "SSH-2.0-EasyRMM",
		Timeout:       handshakeWait,
	}
	sc, chans, reqs, err := ssh.NewClientConn(pc, proof.Addr.String(), cfg)
	h.banner = cleanText(pc.line(), maxBanner)
	switch {
	case pin == "" && h.seen && errors.Is(err, errProbeDone):
		_ = conn.Close()
		return nil, h, proof, nil
	case err != nil && h.changed:
		_ = conn.Close()
		return nil, h, proof, refuse("host_key_changed")
	case err != nil && h.seen:
		_ = conn.Close()
		return nil, h, proof, refuse("guest_auth_failed")
	case err != nil:
		_ = conn.Close()
		return nil, h, proof, refuse("ssh_unreachable")
	}
	_ = conn.SetDeadline(time.Time{})
	return ssh.NewClient(sc, chans, reqs), h, proof, nil
}

// closeOnDone closes the connection when the action's context ends, so a stuck read does not outlive it.
func closeOnDone(ctx context.Context, c net.Conn) {
	go func() {
		<-ctx.Done()
		_ = c.Close()
	}()
}

// authMethods builds the SSH authentication from the account. A key that cannot be read is ssh_key_invalid.
func authMethods(c creds) ([]ssh.AuthMethod, *hvrelay.Refusal) {
	var methods []ssh.AuthMethod
	if len(c.Key) > 0 {
		pem, err := base64.StdEncoding.DecodeString(string(c.Key))
		if err != nil {
			return nil, refuse("ssh_key_invalid")
		}
		defer clear(pem)
		var signer ssh.Signer
		if len(c.Passphrase) > 0 {
			signer, err = ssh.ParsePrivateKeyWithPassphrase(pem, c.Passphrase)
		} else {
			signer, err = ssh.ParsePrivateKey(pem)
		}
		if err != nil {
			return nil, refuse("ssh_key_invalid")
		}
		methods = append(methods, ssh.PublicKeys(signer))
	}
	if len(c.Password) > 0 {
		pw := string(c.Password)
		methods = append(methods, ssh.Password(pw), ssh.KeyboardInteractive(func(_, _ string, questions []string, _ []bool) ([]string, error) {
			answers := make([]string, len(questions))
			for i := range answers {
				answers[i] = pw
			}
			return answers, nil
		}))
	}
	if len(methods) == 0 {
		return nil, refuse("bad_params")
	}
	return methods, nil
}

// limitedBuffer keeps the first maxOutput bytes of what a command writes.
type limitedBuffer struct{ bytes.Buffer }

func (b *limitedBuffer) Write(p []byte) (int, error) {
	if room := maxOutput - b.Len(); room > 0 {
		b.Buffer.Write(p[:min(len(p), room)])
	}
	return len(p), nil
}

// outcome is what one command did.
type outcome struct {
	out, errOut string
	status      int
}

// runIn runs one command in its own SSH session with the given standard input, which is zeroed once sent. The command is a fixed
// string: secrets are never in it.
func runIn(ctx context.Context, cl *ssh.Client, cmd string, stdin []byte) (outcome, error) {
	defer clear(stdin)
	s, err := cl.NewSession()
	if err != nil {
		return outcome{}, err
	}
	defer s.Close()
	var o, e limitedBuffer
	s.Stdout, s.Stderr = &o, &e
	if stdin != nil {
		s.Stdin = bytes.NewReader(stdin)
	}
	cctx, cancel := context.WithTimeout(ctx, commandWait)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- s.Run(cmd) }()
	select {
	case err = <-done:
	case <-cctx.Done():
		_ = s.Close()
		return outcome{}, cctx.Err()
	}
	res := outcome{out: o.String(), errOut: e.String()}
	var ee *ssh.ExitError
	switch {
	case err == nil:
	case errors.As(err, &ee):
		res.status = ee.ExitStatus()
	default:
		return outcome{}, err
	}
	return res, nil
}

// validCurlPin says a curl public-key pin is empty or in curl's own form.
func validCurlPin(p string) bool { return p == "" || curlPinPattern.MatchString(p) }

package hvrelay

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/netip"
	"regexp"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/time/rate"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// Native action names (the winmod catalog's Native field and the job's Script).
const (
	NativeOpen  = "hyperv.relay_open"
	NativeClose = "hyperv.relay_close"
	// ResultVersion is the version the result line carries.
	ResultVersion = 1
)

const (
	bufferBytes    = 64 << 10
	targetDialWait = 15 * time.Second
	// authorizeWait is the longest the proof of a guest address may take (two reads of the host and an ARP request). The server
	// gives up on a session that has no stream after 30 seconds, so a host that is slow to read must refuse with address_unknown
	// well before that and not leave the viewer to wait for the timeout.
	authorizeWait  = 12 * time.Second
	serverDialWait = 20 * time.Second
	maxText        = 1 << 10
	pcbMaxBytes    = hvaccess.PCBSizeMax
)

var (
	sessionPattern = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)
	streamPath     = regexp.MustCompile(`^/api/agent/v1/hyperv/relay/[0-9a-fA-F-]{36}$`)
)

// Stream is the agent's end of the server's relay stream: binary messages are the target's bytes, text messages are one
// hvaccess.ControlFrame. *websocket.Conn adapts to it in agent/client.
type Stream interface {
	Read(ctx context.Context) (text bool, p []byte, err error)
	Write(ctx context.Context, text bool, p []byte) error
	// Close ends the stream, telling the server the reason (a close reason or refusal code).
	Close(reason string)
}

// StreamDialer dials the server's agent stream for a session with the one-time token, in a header and never in the URL.
// It builds the address from the agent's own server configuration, so no address from a job is dialed.
type StreamDialer func(ctx context.Context, sessionID string, token []byte) (Stream, error)

// Config wires a Manager.
type Config struct {
	Host HostView
	Dial StreamDialer
	// DenyAddrs are the server's addresses (the agent's own connection to it): never a guest target.
	DenyAddrs func() []netip.Addr
	Log       *slog.Logger
	// DialTarget dials a literal address and port, optionally from a local address. The default is dialLiteral; tests replace it.
	DialTarget func(ctx context.Context, local netip.Addr, zone string, to netip.AddrPort) (net.Conn, error)
	// Watchdog and Ping are the server stream's silence limit and the check interval; zero means the contract's values.
	Watchdog time.Duration
	Tick     time.Duration
	// MaxAge is the longest a relay lives, whatever the server says; zero means the contract's hard maximum.
	MaxAge time.Duration
	// AuthorizeWait is the longest the proof of a guest address may take; zero means 12 seconds.
	AuthorizeWait time.Duration
	// SetupWait is how long a relay waits for the viewer's first bytes; zero means the contract's 20 seconds.
	SetupWait time.Duration
	// Rate is bytes per second each way; zero means the contract's 16 MiB/s.
	Rate int
	// Accounts makes the temporary console accounts. Nil means a console cannot sign in with one (account_refused).
	Accounts Accounts
	// RDP reads this computer's own Remote Desktop settings for a device RDP relay; nil means every such open is refused.
	RDP RDPView
	// EnhancedBuilt says the console's enhanced-mode suffix is accepted in the pre-connection string.
	EnhancedBuilt bool
}

// Manager owns every relay of the agent. There is no state on disk.
type Manager struct {
	cfg  Config
	ctx  context.Context
	mu   sync.Mutex
	live map[string]*relay
}

// NewManager makes a Manager whose relays all end when ctx ends.
func NewManager(ctx context.Context, cfg Config) *Manager {
	if cfg.Log == nil {
		cfg.Log = slog.New(slog.NewTextHandler(io.Discard, nil))
	}
	if cfg.DialTarget == nil {
		cfg.DialTarget = dialLiteral
	}
	if cfg.DenyAddrs == nil {
		cfg.DenyAddrs = func() []netip.Addr { return nil }
	}
	if cfg.Watchdog <= 0 {
		cfg.Watchdog = hvaccess.LimitAgentWatchdogSeconds * time.Second
	}
	if cfg.Tick <= 0 {
		cfg.Tick = 5 * time.Second
	}
	if cfg.MaxAge <= 0 {
		cfg.MaxAge = hvaccess.LimitMaxHoursMax * time.Hour
	}
	if cfg.SetupWait <= 0 {
		cfg.SetupWait = hvaccess.LimitSetupSeconds * time.Second
	}
	if cfg.AuthorizeWait <= 0 {
		cfg.AuthorizeWait = authorizeWait
	}
	if cfg.Rate <= 0 {
		cfg.Rate = hvaccess.LimitBytesPerSecond
	}
	return &Manager{cfg: cfg, ctx: ctx, live: map[string]*relay{}}
}

// Count is the number of relays open now.
func (m *Manager) Count() int {
	m.mu.Lock()
	defer m.mu.Unlock()
	return len(m.live)
}

// DeviceRDPEndpoints are the local ends (address and port) of the connections the open device RDP relays hold to this computer's own
// Remote Desktop listener. The session that listener makes for one of them reports exactly that address and port as its remote end,
// which is how the wallpaper tells an RDP session EasyRMM brokered from every other session.
func (m *Manager) DeviceRDPEndpoints() []netip.AddrPort {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []netip.AddrPort
	for _, r := range m.live {
		if r.kind == hvaccess.KindDeviceRDP && r.local.IsValid() {
			out = append(out, r.local)
		}
	}
	return out
}

type relay struct {
	id, kind, vmName, vmID string
	proof                  Proof
	req                    Request
	target                 net.Conn
	// local is the local end of a device RDP relay's own connection to the Remote Desktop listener (guarded by Manager.mu).
	local         netip.AddrPort
	stream        Stream
	cancel        context.CancelFunc
	up, down      atomic.Int64 // bytes: viewer to target, target to viewer
	once          sync.Once
	rmu           sync.Mutex
	reason        string
	enhancedBuilt bool
	// acct is the temporary account this relay made (its name; the password is zeroed once sent), removed when the relay ends.
	acct string
}

// decode reads job parameters strictly.
func decode(params []byte, v any) bool {
	dec := json.NewDecoder(bytes.NewReader(params))
	dec.DisallowUnknownFields()
	return dec.Decode(v) == nil && !dec.More()
}

// OpenHandler is the native handler of hyperv.relay_open.
func (m *Manager) OpenHandler() func(ctx context.Context, params []byte) string {
	return func(ctx context.Context, params []byte) string {
		var p hvaccess.RelayOpenParams
		ok := decode(params, &p)
		defer p.Token.Zero()
		if !ok {
			return fail("bad_params")
		}
		res, ref := m.Open(ctx, p)
		if ref != nil {
			return fail(ref.Code)
		}
		return agentproto.NativeResult(ResultVersion, res, "", "")
	}
}

// CloseHandler is the native handler of hyperv.relay_close.
func (m *Manager) CloseHandler() func(ctx context.Context, params []byte) string {
	return func(_ context.Context, params []byte) string {
		var p hvaccess.RelayCloseParams
		if !decode(params, &p) || !sessionPattern.MatchString(p.SessionID) {
			return fail("bad_params")
		}
		m.Close(p.SessionID, hvaccess.CloseOperatorEnded)
		return agentproto.NativeResult(ResultVersion, hvaccess.RelayCloseResult{Ok: true}, "", "")
	}
}

func fail(code string) string {
	r := &Refusal{Code: code}
	return agentproto.NativeResult(ResultVersion, nil, code, r.Message())
}

// Close ends one relay with the reason; false when there is none.
func (m *Manager) Close(sessionID, reason string) bool {
	m.mu.Lock()
	r := m.live[sessionID]
	m.mu.Unlock()
	if r == nil {
		return false
	}
	r.end(reason)
	return true
}

func (r *relay) end(reason string) {
	r.once.Do(func() {
		r.rmu.Lock()
		r.reason = reason
		r.rmu.Unlock()
		r.cancel()
	})
}

func (r *relay) got() string {
	r.rmu.Lock()
	defer r.rmu.Unlock()
	return r.reason
}

// Open proves the target, connects to it, dials the server's stream, says ready and starts the relay, which outlives the job.
func (m *Manager) Open(ctx context.Context, p hvaccess.RelayOpenParams) (hvaccess.RelayOpenResult, *Refusal) {
	res, _, ref := m.open(ctx, p)
	return res, ref
}

// open is Open, and also returns the device RDP relay's local port (zero for the other kinds).
func (m *Manager) open(ctx context.Context, p hvaccess.RelayOpenParams) (hvaccess.RelayOpenResult, int, *Refusal) {
	req, ref := m.validate(p)
	if ref != nil {
		return hvaccess.RelayOpenResult{}, 0, ref
	}
	m.mu.Lock()
	switch {
	case m.live[p.SessionID] != nil:
		m.mu.Unlock()
		return hvaccess.RelayOpenResult{}, 0, refuse("bad_params")
	case len(m.live) >= hvaccess.LimitRelaysPerAgent:
		m.mu.Unlock()
		return hvaccess.RelayOpenResult{}, 0, refuse("relay_limit")
	}
	rctx, cancel := context.WithTimeout(m.ctx, m.cfg.MaxAge)
	r := &relay{id: p.SessionID, kind: p.Kind, vmID: p.VMID, req: req, cancel: cancel, enhancedBuilt: m.cfg.EnhancedBuilt}
	m.live[p.SessionID] = r // the slot is held from here, so two opens cannot both pass the cap
	m.mu.Unlock()
	done := false
	defer func() {
		if !done {
			cancel()
			m.drop(r)
			m.removeAccount(r)
		}
	}()

	var res hvaccess.RelayOpenResult
	var pw hvaccess.Secret
	var local netip.Addr
	var to netip.AddrPort
	var zone string
	devicePort := 0
	switch p.Kind {
	case hvaccess.KindDeviceRDP:
		// The device's own listener: the port comes from this computer's registry and the address is the loopback literal.
		port, ref := m.openDevice()
		if ref != nil {
			return res, 0, ref
		}
		devicePort = port
		r.vmName = "this computer"
		to = netip.AddrPortFrom(netip.MustParseAddr(loopbackAddr), uint16(port)) //nolint:gosec // 1..65535, checked
	case hvaccess.KindConsole:
		snap, err := m.cfg.Host.Snapshot(ctx, p.VMID)
		if err != nil {
			return res, 0, refuse("not_found")
		}
		if snap.VM != nil {
			r.vmName = snap.VM.Name
		}
		if ref := CheckConsole(snap, p.VMID); ref != nil {
			return res, 0, ref
		}
		to = netip.AddrPortFrom(netip.MustParseAddr(ConsoleAddr), ConsolePort)
		if p.TempAccount {
			var ref *Refusal
			pw, ref = m.makeAccount(ctx, r, p)
			if ref != nil {
				return res, 0, ref
			}
			defer pw.Zero()
		}
	default:
		req.Deny = append(append([]netip.Addr(nil), req.Deny...), m.cfg.DenyAddrs()...)
		r.req = req
		proof, ref := m.authorizeGuest(ctx, req)
		if ref != nil {
			return res, 0, ref
		}
		r.proof = proof
		local, zone = proof.Source, proof.Zone
		port := req.Port
		if port == 0 {
			port = DefaultRDP
		}
		to = netip.AddrPortFrom(proof.Addr, uint16(port)) //nolint:gosec // 1..65535, checked
		res.Address = proof.Addr.String()
		r.vmName = proof.VMName
	}
	dctx, dcancel := context.WithTimeout(ctx, targetDialWait)
	conn, err := m.cfg.DialTarget(dctx, local, zone, to)
	dcancel()
	if err != nil {
		switch p.Kind {
		case hvaccess.KindConsole:
			return res, 0, refuse("vm_not_running")
		case hvaccess.KindDeviceRDP:
			return res, 0, refuse("rdp_off") // nothing listens on the loopback port
		}
		return res, 0, refuse("not_rdp")
	}
	r.target = conn
	if p.Kind == hvaccess.KindDeviceRDP {
		if la, ok := conn.LocalAddr().(*net.TCPAddr); ok {
			if ap := la.AddrPort(); ap.IsValid() {
				m.mu.Lock()
				r.local = netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port())
				m.mu.Unlock()
			}
		}
	}
	defer func() {
		if !done {
			_ = conn.Close()
		}
	}()
	if p.Kind == hvaccess.KindGuestRDP {
		// Rule 3: the connection's own remote address, proven again, before one byte is copied.
		ra, ok := addrOf(conn.RemoteAddr())
		if !ok {
			return res, 0, refuse("target_changed")
		}
		if ref := Recheck(ctx, m.cfg.Host, r.proof, ra); ref != nil {
			return res, 0, ref
		}
	}
	sctx, scancel := context.WithTimeout(ctx, serverDialWait)
	st, err := m.cfg.Dial(sctx, p.SessionID, p.Token.Reveal())
	scancel()
	if err != nil {
		return res, 0, refuse("agent_lost")
	}
	r.stream = st
	if r.acct != "" {
		// The account's name and password go to the server once, before ready, and are zeroed by the deferred Zero above.
		frame := accountFrame(r.acct, pw)
		err := st.Write(ctx, true, frame)
		for i := range frame {
			frame[i] = 0
		}
		if err != nil {
			st.Close(hvaccess.CloseAgentStreamClosed)
			return res, 0, refuse("agent_lost")
		}
	}
	if err := st.Write(ctx, true, controlFrame(hvaccess.ControlReady, "")); err != nil {
		st.Close(hvaccess.CloseAgentStreamClosed)
		return res, 0, refuse("agent_lost")
	}
	done = true
	m.cfg.Log.Info("hyper-v relay opened", "session", p.SessionID, "kind", p.Kind, "vm", r.vmName)
	go m.run(rctx, r)
	res.Ok = true
	return res, devicePort, nil
}

// authorizeGuest proves a guest address within the configured time; a host that does not answer in time gives address_unknown.
func (m *Manager) authorizeGuest(ctx context.Context, req Request) (Proof, *Refusal) {
	actx, cancel := context.WithTimeout(ctx, m.cfg.AuthorizeWait)
	defer cancel()
	type answer struct {
		p Proof
		r *Refusal
	}
	ch := make(chan answer, 1)
	go func() {
		p, r := AuthorizeGuest(actx, m.cfg.Host, req, true)
		ch <- answer{p, r}
	}()
	select {
	case a := <-ch:
		return a.p, a.r
	case <-actx.Done():
		return Proof{}, refuse("address_unknown")
	}
}

func (m *Manager) drop(r *relay) {
	m.mu.Lock()
	if m.live[r.id] == r {
		delete(m.live, r.id)
	}
	m.mu.Unlock()
}

func (m *Manager) validate(p hvaccess.RelayOpenParams) (Request, *Refusal) {
	bad := refuse("bad_params")
	if p.Kind == hvaccess.KindDeviceRDP {
		// The computer's own listener: no VM, no address, no port may be named.
		if p.VMID != "" || p.Address != "" || p.Port != 0 || !sessionPattern.MatchString(p.SessionID) || len(p.Token) == 0 || len(p.Token) > 256 ||
			(p.StreamURL != "" && !streamPath.MatchString(pathOf(p.StreamURL))) {
			return Request{}, bad
		}
		return Request{Kind: p.Kind}, nil
	}
	if !sessionPattern.MatchString(p.SessionID) || !sessionPattern.MatchString(trimBraces(p.VMID)) || len(p.Token) == 0 || len(p.Token) > 256 {
		return Request{}, bad
	}
	// The stream address is the agent's own configuration; the job may only name the path it expects, which is checked, not used.
	if p.StreamURL != "" && !streamPath.MatchString(pathOf(p.StreamURL)) {
		return Request{}, bad
	}
	req := Request{Kind: p.Kind, VMID: trimBraces(p.VMID), Address: p.Address, Port: p.Port}
	if p.TempAccount && p.Kind != hvaccess.KindConsole {
		return Request{}, bad // only a console signs in with a temporary account
	}
	if p.HardSeconds < 0 || p.HardSeconds > hvaccess.LimitMaxHoursMax*3600 {
		return Request{}, bad
	}
	switch p.Kind {
	case hvaccess.KindConsole:
		if p.Address != "" || p.Port != 0 {
			return Request{}, bad // the console's target is fixed; nobody may name one
		}
	case hvaccess.KindGuestRDP:
		if p.Address == "" {
			return Request{}, refuse("address_unknown")
		}
		if p.Port != 0 && !ValidPort(p.Port) {
			return Request{}, refuse("target_not_vm_address")
		}
	default:
		return Request{}, bad
	}
	return req, nil
}

func trimBraces(s string) string {
	if len(s) == 38 && s[0] == '{' && s[37] == '}' {
		return s[1:37]
	}
	return s
}

// pathOf returns the path of a URL without parsing anything that could resolve a name.
func pathOf(u string) string {
	for i := 0; i+2 < len(u); i++ {
		if u[i] == ':' && u[i+1] == '/' && u[i+2] == '/' {
			rest := u[i+3:]
			for j := 0; j < len(rest); j++ {
				if rest[j] == '/' {
					return rest[j:]
				}
			}
			return ""
		}
	}
	return u
}

func addrOf(a net.Addr) (netip.Addr, bool) {
	t, ok := a.(*net.TCPAddr)
	if !ok {
		return netip.Addr{}, false
	}
	ap := t.AddrPort()
	return ap.Addr(), ap.IsValid()
}

func controlFrame(t, reason string) []byte {
	b, _ := json.Marshal(hvaccess.ControlFrame{T: t, Reason: reason}) // two strings
	return b
}

// run copies bytes both ways until one side ends, the watchdog fires or the relay is closed. It never logs a payload.
func (m *Manager) run(ctx context.Context, r *relay) {
	defer func() {
		m.recovered(r)
		_ = r.target.Close()
		m.removeAccount(r)
		reason := r.got()
		if reason == "" {
			reason = hvaccess.CloseAgentStreamClosed
		}
		r.stream.Close(reason)
		m.cfg.Log.Info("hyper-v relay closed", "session", r.id, "kind", r.kind, "vm", r.vmName, "reason", reason,
			"bytes_up", r.up.Load(), "bytes_down", r.down.Load())
		m.drop(r)
	}()
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	// A closed target or a canceled context unblocks both loops.
	go func() {
		<-ctx.Done()
		_ = r.target.Close()
	}()
	var lastPing atomic.Int64
	lastPing.Store(time.Now().UnixNano())
	var wg sync.WaitGroup
	wg.Add(3)
	go func() { // server stream to target
		defer wg.Done()
		defer cancel()
		defer m.recovered(r)
		m.fromStream(ctx, r, &lastPing)
	}()
	go func() { // target to server stream
		defer wg.Done()
		defer cancel()
		defer m.recovered(r)
		m.fromTarget(ctx, r)
	}()
	go func() { // watchdog
		defer wg.Done()
		defer m.recovered(r)
		t := time.NewTicker(m.cfg.Tick)
		defer t.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-t.C:
				if time.Since(time.Unix(0, lastPing.Load())) > m.cfg.Watchdog {
					r.end(hvaccess.CloseAgentStreamClosed)
					return
				}
			}
		}
	}()
	<-ctx.Done()
	if r.got() == "" && errors.Is(context.Cause(ctx), context.DeadlineExceeded) {
		r.end(hvaccess.CloseHardTimeout)
	}
	_ = r.target.Close()
	// Closing the stream unblocks its reader.
	r.stream.Close(r.reasonOr(hvaccess.CloseAgentStreamClosed))
	wg.Wait()
}

// recovered stops a panic in one of a relay's goroutines from taking the agent down: it ends the relay and logs a code, never
// the panic's text (which could hold a secret).
func (m *Manager) recovered(r *relay) {
	if x := recover(); x != nil {
		r.end(hvaccess.CloseAgentLost)
		m.cfg.Log.Error("hyper-v relay failed", "session", r.id, "code", "panic")
	}
}

func (r *relay) reasonOr(d string) string {
	if g := r.got(); g != "" {
		return g
	}
	return d
}

// fromStream reads the server's stream. Binary messages go to the target (after the first-bytes guard); text messages are
// control frames.
func (m *Manager) fromStream(ctx context.Context, r *relay, lastPing *atomic.Int64) {
	limit := rate.NewLimiter(rate.Limit(m.cfg.Rate), 1<<20)
	var first []byte // bytes held until the first PDU (console) or header (guest) is checked
	passing := false
	setup := time.AfterFunc(m.cfg.SetupWait, func() {
		if !passing {
			r.end(hvaccess.CloseSetupTimeout)
		}
	})
	defer setup.Stop()
	for {
		text, p, err := r.stream.Read(ctx)
		if err != nil {
			if ctx.Err() == nil { // not our own ending (a hard maximum, the agent stopping): the stream went away
				r.end(hvaccess.CloseAgentStreamClosed)
			}
			return
		}
		if text {
			if len(p) > maxText {
				r.end(hvaccess.CloseProtocolViolation)
				return
			}
			var f hvaccess.ControlFrame
			if !decode(p, &f) {
				continue // never interpreted as bytes, never fatal
			}
			switch f.T {
			case hvaccess.ControlPing:
				lastPing.Store(time.Now().UnixNano())
				if r.stream.Write(ctx, true, controlFrame(hvaccess.ControlPong, "")) != nil {
					r.end(hvaccess.CloseAgentStreamClosed)
					return
				}
			case hvaccess.ControlClose:
				r.end(closeReasonFrom(f.Reason))
				return
			}
			continue
		}
		if !passing {
			first = append(first, p...)
			rest, code := r.firstBytes(first)
			switch {
			case code == errNeedMore:
				continue
			case code != "":
				r.end(code)
				return
			}
			passing = true
			setup.Stop()
			p, first = rest, nil
		}
		if len(p) == 0 {
			continue
		}
		if !m.copyOut(ctx, r, limit, p) {
			return
		}
	}
}

const errNeedMore = "need_more"

// firstBytes checks the start of the viewer's bytes. A console accepts exactly one pre-connection PDU of the authorized VM
// and passes everything after it through unread; a guest must start with a TPKT header or one such PDU. It returns what to
// forward, or a close reason.
func (r *relay) firstBytes(b []byte) ([]byte, string) {
	if r.kind == hvaccess.KindConsole {
		if !pcbStart(b) {
			return nil, hvaccess.ClosePCBMismatch
		}
		_, _, err := hvaccess.ParsePCB(b, r.vmID, r.enhancedBuilt)
		switch {
		case errors.Is(err, hvaccess.ErrPCBShort):
			if len(b) > pcbMaxBytes {
				return nil, hvaccess.ClosePCBMismatch
			}
			return nil, errNeedMore
		case err != nil:
			return nil, hvaccess.ClosePCBMismatch
		}
		return b, "" // the PDU, and whatever follows it, unread
	}
	if len(b) < 2 {
		return nil, errNeedMore
	}
	if b[0] == 3 && b[1] == 0 {
		return b, ""
	}
	if r.kind == hvaccess.KindDeviceRDP {
		return nil, hvaccess.CloseProtocolViolation // the computer's own listener takes TPKT only; a pre-connection PDU is refused
	}
	if !pcbStart(b) {
		return nil, hvaccess.CloseNotRDP
	}
	_, _, err := hvaccess.ParsePCB(b, r.vmID, false)
	switch {
	case errors.Is(err, hvaccess.ErrPCBShort) && len(b) <= pcbMaxBytes:
		return nil, errNeedMore
	case err != nil:
		return nil, hvaccess.CloseNotRDP
	}
	return b, ""
}

// pcbStart says the first bytes can still be the start of a pre-connection PDU: its size field is 16 to 256, so the low 16 bits
// say at once that a stream is not one (no waiting for four bytes).
func pcbStart(b []byte) bool {
	if len(b) < 2 {
		return true
	}
	n := int(b[0]) | int(b[1])<<8
	return n >= hvaccess.PCBSizeMin && n <= hvaccess.PCBSizeMax
}

func closeReasonFrom(s string) string {
	if _, ok := hvaccess.CloseReasonFor(s); ok {
		return s
	}
	return hvaccess.CloseOperatorEnded
}

func (m *Manager) copyOut(ctx context.Context, r *relay, limit *rate.Limiter, p []byte) bool {
	for len(p) > 0 {
		n := min(len(p), bufferBytes)
		if limit.WaitN(ctx, n) != nil {
			return false
		}
		w, err := r.target.Write(p[:n])
		r.up.Add(int64(w))
		if err != nil {
			r.end(hvaccess.CloseAgentStreamClosed)
			return false
		}
		p = p[n:]
	}
	return true
}

// fromTarget copies the target's bytes to the stream as binary messages. For a guest the first bytes must be a TPKT header.
func (m *Manager) fromTarget(ctx context.Context, r *relay) {
	limit := rate.NewLimiter(rate.Limit(m.cfg.Rate), 1<<20)
	buf := make([]byte, hvaccess.NativeLimitDataChunkBytes) // one frame never exceeds the gateway's data packet
	first := true
	for {
		n, err := r.target.Read(buf)
		if n > 0 {
			if first && r.kind != hvaccess.KindConsole && (n < 2 || buf[0] != 3 || buf[1] != 0) {
				r.end(hvaccess.CloseNotRDP)
				return
			}
			first = false
			if limit.WaitN(ctx, n) != nil {
				return
			}
			if r.stream.Write(ctx, false, buf[:n]) != nil {
				r.end(hvaccess.CloseAgentStreamClosed)
				return
			}
			r.down.Add(int64(n))
		}
		if err != nil {
			if ctx.Err() == nil {
				r.end(hvaccess.CloseAgentStreamClosed)
			}
			return
		}
	}
}

// makeAccount makes the relay's temporary account: a random name and password, valid until the session's hard end plus a margin,
// with console rights to the one VM. It returns the password for the account frame; the caller zeroes it. A refusal means
// nothing was made.
func (m *Manager) makeAccount(ctx context.Context, r *relay, p hvaccess.RelayOpenParams) (hvaccess.Secret, *Refusal) {
	if m.cfg.Accounts == nil {
		return nil, refuse("account_refused")
	}
	name, err := NewAccountName()
	if err != nil {
		return nil, refuse("account_refused")
	}
	pw, err := NewPassword()
	if err != nil {
		return nil, refuse("account_refused")
	}
	hard := time.Duration(p.HardSeconds) * time.Second
	if hard <= 0 || hard > m.cfg.MaxAge {
		hard = m.cfg.MaxAge
	}
	// The name is held before the account exists, so a failure part-way is still cleaned up.
	r.rmu.Lock()
	r.acct = name
	r.rmu.Unlock()
	if ref := m.cfg.Accounts.Create(ctx, CreateRequest{User: name, Password: pw, VMID: r.vmID, Expires: time.Now().Add(hard + accountMargin)}); ref != nil {
		pw.Zero()
		r.rmu.Lock()
		r.acct = ""
		r.rmu.Unlock()
		return nil, ref
	}
	m.cfg.Log.Info("hyper-v console account made", "session", r.id, "account", name)
	return pw, nil
}

// removeAccount revokes and deletes the relay's temporary account, once. It runs on every way a relay ends; the dead-man
// (Sweep) covers an agent that stops before it can.
func (m *Manager) removeAccount(r *relay) {
	r.rmu.Lock()
	name := r.acct
	r.acct = ""
	r.rmu.Unlock()
	if name == "" || m.cfg.Accounts == nil {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), scriptWait)
	defer cancel()
	if err := m.cfg.Accounts.Remove(ctx, name, r.vmID); err != nil {
		m.cfg.Log.Warn("hyper-v console account not removed; the sweep will remove it", "session", r.id, "account", name)
		return
	}
	m.cfg.Log.Info("hyper-v console account removed", "session", r.id, "account", name)
}

// liveAccounts are the names of the accounts of relays running now.
func (m *Manager) liveAccounts() []string {
	m.mu.Lock()
	defer m.mu.Unlock()
	var out []string
	for _, r := range m.live {
		r.rmu.Lock()
		if r.acct != "" {
			out = append(out, r.acct)
		}
		r.rmu.Unlock()
	}
	return out
}

// Sweep is the dead-man: it removes the temporary accounts nobody owns. At the agent's start (all) every such account is
// removed, since no relay survives an agent; afterwards, those past their expiry, never one of a running relay.
func (m *Manager) Sweep(ctx context.Context, all bool) {
	if m.cfg.Accounts == nil {
		return
	}
	names, err := m.cfg.Accounts.Sweep(ctx, all, m.liveAccounts())
	if err != nil {
		m.cfg.Log.Warn("hyper-v console account sweep failed")
		return
	}
	for _, name := range names {
		m.cfg.Log.Info("hyper-v console account removed by the sweep", "account", name)
	}
}

// RunSweeper sweeps at start and then every SweepEvery until the manager's context ends.
func (m *Manager) RunSweeper() {
	go func() {
		m.Sweep(m.ctx, true)
		t := time.NewTicker(SweepEvery)
		defer t.Stop()
		for {
			select {
			case <-m.ctx.Done():
				return
			case <-t.C:
				m.Sweep(m.ctx, false)
			}
		}
	}()
}

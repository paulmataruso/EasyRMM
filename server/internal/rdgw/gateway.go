package rdgw

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// Broker is what the server gives the gateway: whether to answer at all, and what a token means. The package has no database.
type Broker interface {
	// Armed says whether a native token is outstanding that this client key may use. False means a 404 before the upgrade.
	Armed(key AddrKey) bool
	// Redeem spends the token. A failure is a *Denied.
	Redeem(ctx context.Context, token string, addr netip.Addr, clientName string) (Session, error)
}

// Session is one redeemed token.
type Session interface {
	ID() uuid.UUID
	// Kind is the session's kind (hvaccess.Kind*), for the log.
	Kind() string
	// Auth answers tunnel auth: the redirFlags and the idle timeout in minutes, from the organization's settings.
	Auth(ctx context.Context) (redirFlags uint32, idleTimeoutMinutes uint32, err error)
	// Watch gives the session its tunnel once the token is redeemed: alive asks the client for an answer, and aborts the
	// connection when none comes. A second use of the token asks it before the session is given up (Tickets).
	Watch(alive func(context.Context) bool)
	// Attach runs at channel create. It records the client's requested name and port (already cleaned) and ignores them,
	// re-checks rights, pushes the job, waits for the agent's stream and returns the client side of the joined pipe.
	Attach(ctx context.Context, requestedName string, requestedPort uint16) (Conn, error)
	// Close ends the session with a close reason of the contract and writes the audit row. Safe to call twice.
	Close(reason string, bytesIn, bytesOut int64)
}

// Conn is the pipe to the relay. The gateway writes the bytes the client sent and reads the bytes for the client, which the
// relay hands over in chunks of at most hvaccess.NativeLimitDataChunkBytes (the gateway splits any larger read itself).
type Conn interface {
	io.ReadWriteCloser
	SetWriteDeadline(time.Time) error
}

// Denied is the one error of Redeem and Attach. Reason is a code of hvaccess.GatewayDenials; the gateway answers the client
// with the HRESULT of DenialCode and the broker has already audited it (rdgw.tunnel_denied).
type Denied struct{ Reason string }

func (d *Denied) Error() string { return "rdgw: denied: " + d.Reason }

// DenialCode is the [MS-TSGU] 2.2.6.1 HRESULT the client is answered with for a denial reason. mstsc shows 0x3000008 for all
// of them; the reason is for the audit and the sessions list.
func DenialCode(reason string) uint32 {
	switch reason {
	case "malformed":
		// E_PROXY_COOKIE_BADPACKET: an invalid cookie packet was sent by the client.
		return hvaccess.EProxyCookieBadPacket
	case "rights_removed", "device_moved", "capability_missing":
		// E_PROXY_RAP_ACCESSDENIED: access to the target is blocked by the gateway's policy.
		return hvaccess.EProxyRapAccessDenied
	case "protocol":
		// HRESULT_CODE(E_PROXY_NOTSUPPORTED): the gateway received an unsupported packet.
		return hvaccess.EProxyNotSupported
	case "unarmed", "unknown", "expired", "used", "session_revoked", "user_disabled", "address_mismatch", "feature_off":
		// E_PROXY_COOKIE_AUTHENTICATION_ACCESS_DENIED: pluggable authentication mode and the user may not connect.
		return hvaccess.EProxyCookieAuthenticationAccessDenied
	}
	return hvaccess.EProxyInternalError
}

// Config builds a Gateway. Zero durations take the contract's values.
type Config struct {
	Broker   Broker
	Observer Observer
	Limits   Limits
	Logger   *slog.Logger
	Now      func() time.Time // the limiter's clock; deadlines use real time
	// ClientAddr names the client of a request (the edge's real-IP handling). The default is the connection's address.
	ClientAddr func(*http.Request) netip.Addr

	UpgradeToToken  time.Duration // from upgrade to a redeemed token
	ClientLost      time.Duration // with no frame from the client
	WriteDeadline   time.Duration // one write to the client
	AgentStreamWait time.Duration // Attach's wait for the agent
	CloseGrace      time.Duration // after the gateway closes, how long it waits for the client's answer
	ProbeWait       time.Duration // for a live tunnel's answer when its token is used again
}

// Gateway serves the RD Gateway endpoint.
type Gateway struct {
	cfg   Config
	lim   *limiter
	stats stats
}

type stats struct{ violations, redeemed, denied, throttled, notFound atomic.Int64 }

// Stats are counters for the health page.
type Stats struct{ Violations, Redeemed, Denied, Throttled, NotFound int64 }

// Stats returns the counters.
func (g *Gateway) Stats() Stats {
	return Stats{g.stats.violations.Load(), g.stats.redeemed.Load(), g.stats.denied.Load(), g.stats.throttled.Load(), g.stats.notFound.Load()}
}

// New builds a Gateway.
func New(cfg Config) *Gateway {
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	if cfg.Observer == nil {
		cfg.Observer = noObserver{}
	}
	if cfg.Logger == nil {
		cfg.Logger = slog.New(slog.DiscardHandler)
	}
	if cfg.ClientAddr == nil {
		cfg.ClientAddr = remoteAddr
	}
	def := func(d *time.Duration, v time.Duration) {
		if *d <= 0 {
			*d = v
		}
	}
	def(&cfg.UpgradeToToken, hvaccess.NativeLimitUpgradeToTokenSeconds*time.Second)
	def(&cfg.ClientLost, hvaccess.NativeLimitClientLostSeconds*time.Second)
	def(&cfg.WriteDeadline, hvaccess.NativeLimitWriteDeadlineSeconds*time.Second)
	def(&cfg.AgentStreamWait, hvaccess.NativeLimitAgentStreamWaitSeconds*time.Second)
	def(&cfg.CloseGrace, 2*time.Second)
	def(&cfg.ProbeWait, hvaccess.NativeLimitReconnectProbeSeconds*time.Second)
	return &Gateway{cfg: cfg, lim: newLimiter(cfg.Limits, cfg.Now, cfg.Observer)}
}

func remoteAddr(r *http.Request) netip.Addr {
	ap, err := netip.ParseAddrPort(r.RemoteAddr)
	if err != nil {
		return netip.Addr{}
	}
	return ap.Addr()
}

// IsGatewayPath says whether path is one the gateway answers (exactly the gateway path).
func IsGatewayPath(path string) bool { return path == hvaccess.GatewayPath }

// IsRefusedPath says whether a path on the gateway's name is one the gateway never serves and answers 404 at once:
// /KdcProxy (mstsc's Kerberos side connection ignores the 404) and RPC over HTTP (mstsc's fallback, which we do not serve).
func IsRefusedPath(path string) bool {
	return path == hvaccess.KDCProxyPath || strings.HasPrefix(path, hvaccess.RPCPathPrefix)
}

func notFound(w http.ResponseWriter) {
	w.Header().Set("Content-Length", "0")
	w.WriteHeader(http.StatusNotFound)
}

// ServeHTTP answers a request to the gateway path. Everything it does not accept is the same 404 with no body, before any
// upgrade: a wrong path or method, no upgrade, an Origin header (a browser cannot make this request), a locked-out client, or
// no token outstanding for the client.
func (g *Gateway) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if !IsGatewayPath(r.URL.Path) || r.ProtoMajor != 1 || r.ProtoMinor < 1 ||
		(r.Method != hvaccess.GatewayMethod && r.Method != http.MethodGet) ||
		!headerHasToken(r.Header, "Connection", "upgrade") || !strings.EqualFold(r.Header.Get("Upgrade"), "websocket") ||
		r.Header.Get("Sec-WebSocket-Version") != "13" || r.Header.Get("Origin") != "" {
		g.stats.notFound.Add(1)
		notFound(w)
		return
	}
	addr := g.cfg.ClientAddr(r)
	key := KeyFor(addr)
	if key == "" || g.lim.lockedOut(key) || !g.cfg.Broker.Armed(key) {
		g.stats.notFound.Add(1)
		notFound(w)
		return
	}
	status, release := g.lim.acquire(key)
	if status != 0 {
		g.stats.throttled.Add(1)
		w.Header().Set("Retry-After", "60")
		w.Header().Set("Content-Length", "0")
		w.WriteHeader(status)
		return
	}
	defer release()

	r.Method = http.MethodGet // coder/websocket accepts GET only; mstsc's RDG_OUT_DATA is GET with another name
	tap := &closeTap{}
	c, err := websocket.Accept(tappedWriter{w, tap}, r, &websocket.AcceptOptions{CompressionMode: websocket.CompressionDisabled})
	if err != nil {
		return // Accept has answered
	}
	nc := websocket.NetConn(r.Context(), c, websocket.MessageBinary)
	c.SetReadLimit(hvaccess.NativeLimitReadLimitBeforeAuthBytes) // NetConn lifts the limit, so this comes after it
	g.run(r.Context(), wire{
		Conn:     nc,
		setLimit: c.SetReadLimit,
		abort:    func() { _ = c.CloseNow() },
		ping:     c.Ping,
		closed:   tap,
	}, addr, key)
}

func headerHasToken(h http.Header, name, token string) bool {
	for _, v := range h.Values(name) {
		for _, t := range strings.Split(v, ",") {
			if strings.EqualFold(strings.TrimSpace(t), token) {
				return true
			}
		}
	}
	return false
}

// wire is the transport under one connection: a stream with deadlines, a way to change the per-message read limit, and a
// hard close for connections that are not worth a closing handshake.
type wire struct {
	net.Conn
	setLimit func(int64)
	abort    func()
	ping     func(context.Context) error // a WebSocket ping, answered by a client that is still there
	closed   *closeTap                   // the client's close frame, if one arrived
}

// alive pings the client and waits for the answer. A tunnel with no answer is dead: its connection is aborted.
func (t *tunnel) alive(ctx context.Context) bool {
	ctx, cancel := context.WithTimeout(ctx, t.g.cfg.ProbeWait)
	defer cancel()
	if t.w.ping == nil || t.w.ping(ctx) == nil {
		return true
	}
	t.finish("client_lost")
	t.w.abort()
	return false
}

// The gateway's own close statuses (2.2.6.1).
const (
	statusGraceful = 0
	// ERROR_BAD_ARGUMENTS: the target unexpectedly closed its connection with the gateway.
	statusTargetError = 0x000000A0
)

type tunnel struct {
	g    *Gateway
	w    wire
	addr netip.Addr
	key  AddrKey
	ctx  context.Context
	log  *slog.Logger

	m     Machine
	token string
	caps  uint32

	sess Session
	conn Conn

	wmu        sync.Mutex
	rmu        sync.Mutex
	reason     string
	bytesIn    atomic.Int64
	writeSince atomic.Int64
	out        atomic.Int64
	pump       sync.WaitGroup

	trace trace
}

// trace is what the one log line at a tunnel's end says (logEnd). It holds no token, cookie, name or payload.
type trace struct {
	start time.Time

	// The main loop's own.
	clientPackets, dataIn       int64
	closeChannel, closeResponse bool

	// Shared with the pump.
	dataOut, maxDataOut         atomic.Int64
	lastWriteBytes, lastWriteAt atomic.Int64 // the last write to the client, tried or done; at is Unix nanoseconds

	// Under rmu: the first error of each kind, and the last write as it stood when the reason was decided.
	readErr, writeErr, targetReadErr, targetWriteErr error
	endBytes                                         int64
	endAge, endAfter                                 time.Duration
}

// note keeps the first error of its kind.
func (t *tunnel) note(dst *error, err error) {
	t.rmu.Lock()
	defer t.rmu.Unlock()
	if *dst == nil {
		*dst = err
	}
}

func (g *Gateway) run(ctx context.Context, w wire, addr netip.Addr, key AddrKey) {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	t := &tunnel{g: g, w: w, addr: addr, key: key, ctx: ctx, log: g.cfg.Logger}
	t.trace.start = time.Now()
	t.loop()
	reason := t.finish("client_lost")
	cancel()
	if t.sess != nil {
		t.sess.Close(reason, t.bytesIn.Load(), t.out.Load())
	}
	if t.conn != nil {
		_ = t.conn.Close()
	}
	// Read before the closing handshake below: a close frame the client sends in answer to ours says nothing about why.
	frame, framed := w.closed.frame()
	switch reason {
	case "client_closed", "agent_stream_closed":
		_ = w.Close()
	default:
		w.abort()
	}
	t.pump.Wait()
	t.logEnd(reason, frame, framed)
}

// logEnd writes the one line a tunnel leaves behind, so that a client that drops a session says as much as it can about why.
func (t *tunnel) logEnd(reason string, frame websocket.CloseError, framed bool) {
	tr := &t.trace
	session, kind := "", ""
	if t.sess != nil {
		session, kind = t.sess.ID().String(), t.sess.Kind()
	}
	t.rmu.Lock()
	defer t.rmu.Unlock()
	attrs := []any{
		"session", session, "kind", kind, "reason", reason, "state", t.m.State().String(),
		"duration_ms", tr.endAfter.Milliseconds(),
		"client_close_channel", tr.closeChannel, "client_close_response", tr.closeResponse,
		"client_packets", tr.clientPackets, "data_in_packets", tr.dataIn, "data_in_bytes", t.bytesIn.Load(),
		"data_out_packets", tr.dataOut.Load(), "data_out_bytes", t.out.Load(), "data_out_max", tr.maxDataOut.Load(),
		"last_write_bytes", tr.endBytes, "last_write_age_ms", tr.endAge.Milliseconds(),
	}
	if framed {
		attrs = append(attrs, "ws_close_code", int(frame.Code), "ws_close_reason", frame.Reason)
	}
	for _, e := range []struct {
		name string
		err  error
	}{{"read_err", tr.readErr}, {"write_err", tr.writeErr}, {"target_read_err", tr.targetReadErr}, {"target_write_err", tr.targetWriteErr}} {
		if e.err != nil {
			attrs = append(attrs, e.name, e.err.Error())
		}
	}
	t.log.Info("rdgw: tunnel ended", attrs...)
}

// finish records why the connection ended; the first reason wins. It returns the reason in force.
func (t *tunnel) finish(reason string) string {
	t.rmu.Lock()
	defer t.rmu.Unlock()
	if t.reason == "" {
		t.reason = reason
		t.trace.endAfter = time.Since(t.trace.start)
		if at := t.trace.lastWriteAt.Load(); at != 0 {
			t.trace.endBytes, t.trace.endAge = t.trace.lastWriteBytes.Load(), time.Since(time.Unix(0, at))
		}
	}
	return t.reason
}

func (t *tunnel) ended() bool {
	t.rmu.Lock()
	defer t.rmu.Unlock()
	return t.reason != ""
}

// write sends one packet to the client under the write deadline. NetConn reports an expired deadline as a bare "context
// canceled" and tears the connection down, so the main loop's read can fail first; writeSince lets it tell that a write had
// been stuck for the whole deadline (the client stopped reading) from a connection that broke.
func (t *tunnel) write(b []byte) error {
	t.wmu.Lock()
	defer t.wmu.Unlock()
	start := time.Now()
	t.writeSince.Store(start.UnixNano())
	t.trace.lastWriteBytes.Store(int64(len(b)))
	t.trace.lastWriteAt.Store(start.UnixNano())
	_ = t.w.SetWriteDeadline(start.Add(t.g.cfg.WriteDeadline))
	_, err := t.w.Write(b)
	if err != nil {
		t.note(&t.trace.writeErr, err)
		if t.stuck(start) {
			t.finish("slow_viewer")
		}
	}
	t.writeSince.Store(0)
	return err
}

// stuck says whether something started at since has been going for (nearly) the whole write deadline.
func (t *tunnel) stuck(since time.Time) bool {
	return time.Since(since) >= t.g.cfg.WriteDeadline*9/10
}

func (t *tunnel) slowWrite() bool {
	ns := t.writeSince.Load()
	return ns != 0 && t.stuck(time.Unix(0, ns))
}

func (t *tunnel) classifyRead(err error) string {
	switch {
	case t.slowWrite():
		return "slow_viewer"
	case t.ctx.Err() != nil && errors.Is(err, context.Canceled):
		return "server_stopping"
	case errors.Is(err, ErrProtocol), websocket.CloseStatus(err) == websocket.StatusMessageTooBig:
		return "protocol_violation"
	case errors.Is(err, io.EOF):
		// A close frame, or the connection shut in good order: a client that is closed does not always say more than that.
		return "client_closed"
	}
	return "client_lost"
}

// violation ends the connection for a packet the gateway does not accept: a close if a tunnel exists, then a disconnect.
func (t *tunnel) violation(err error) {
	t.g.stats.violations.Add(1)
	t.g.cfg.Observer.Denied(t.key, "protocol")
	t.log.Info("rdgw: protocol violation", "state", t.m.State().String(), "err", err.Error())
	if t.m.State() >= StateTunnel {
		_ = t.write(EncodeClose(false, hvaccess.EProxyNotSupported))
	}
	t.finish("protocol_violation")
}

func (t *tunnel) loop() {
	g := t.g
	limit := uint32(hvaccess.NativeLimitReadLimitBeforeAuthBytes)
	_ = t.w.SetReadDeadline(time.Now().Add(g.cfg.UpgradeToToken))
	for {
		p, err := ReadPacket(t.w, limit)
		if err != nil {
			t.note(&t.trace.readErr, err)
		} else {
			t.trace.clientPackets++
			switch p.(type) {
			case Data:
				t.trace.dataIn++
			case CloseChannel:
				t.trace.closeChannel = true
			case CloseChannelResponse:
				t.trace.closeResponse = true
			}
		}
		if t.ended() {
			return // the pump closed the channel; whatever came back, we are done
		}
		if err != nil {
			if errors.Is(err, ErrProtocol) {
				t.violation(err)
				return
			}
			t.finish(t.classifyRead(err))
			return
		}
		if t.sess != nil {
			_ = t.w.SetReadDeadline(time.Now().Add(g.cfg.ClientLost))
		}
		act, err := t.m.Step(p)
		if err != nil {
			t.violation(err)
			return
		}
		switch act {
		case ActKeepalive, ActCloseAck, ActNone:
		case ActHandshake:
			if !t.handshake(p.(HandshakeRequest)) {
				return
			}
		case ActTunnelCreate:
			if !t.tunnelCreate(p.(TunnelCreate)) {
				return
			}
		case ActTunnelAuth:
			if !t.tunnelAuth(p.(TunnelAuth)) {
				return
			}
		case ActChannelCreate:
			if !t.channelCreate(p.(ChannelCreate)) {
				return
			}
			limit = hvaccess.NativeLimitReadLimitOpenBytes
		case ActData:
			if !t.data(p.(Data)) {
				return
			}
		case ActClose:
			_ = t.write(EncodeClose(true, statusGraceful))
			t.finish("client_closed")
			return
		}
	}
}

func (t *tunnel) handshake(p HandshakeRequest) bool {
	switch {
	case p.Major != 1:
		_ = t.write(EncodeHandshakeResponse(hvaccess.EProxyNotSupported, 0))
		t.refuse("protocol")
		return false
	case p.ExtAuth&uint16(hvaccess.ExtAuthPaa) == 0:
		// E_PROXY_UNSUPPORTED_AUTHENTICATION_METHOD: this gateway is in pluggable authentication mode only.
		_ = t.write(EncodeHandshakeResponse(hvaccess.EProxyUnsupportedAuthenticationMethod, 0))
		t.refuse("malformed")
		return false
	}
	if t.write(EncodeHandshakeResponse(0, uint16(hvaccess.ExtAuthPaa))) != nil {
		return t.fail("client_lost")
	}
	return true
}

// refuse ends the connection for a refusal the gateway made itself.
func (t *tunnel) refuse(reason string) {
	t.g.stats.denied.Add(1)
	t.g.cfg.Observer.Denied(t.key, reason)
	t.finish("protocol_violation")
}

// fail records a write failure; it always returns false.
func (t *tunnel) fail(reason string) bool {
	t.finish(reason)
	return false
}

func (t *tunnel) tunnelCreate(p TunnelCreate) bool {
	if p.Fields&uint16(hvaccess.TunnelFieldPaaCookie) == 0 {
		_ = t.write(EncodeTunnelResponse(hvaccess.EProxyUnsupportedAuthenticationMethod, 0))
		t.g.lim.failed(t.key)
		t.refuse("malformed")
		return false
	}
	tok, err := TokenFromCookie(p.PAACookie)
	if err != nil {
		_ = t.write(EncodeTunnelResponse(DenialCode("malformed"), 0))
		t.g.lim.unknownToken(t.key)
		t.g.lim.failed(t.key)
		t.refuse("malformed")
		return false
	}
	t.token = tok
	t.caps = p.Caps & hvaccess.CapIdleTimeout
	if t.write(EncodeTunnelResponse(0, t.caps)) != nil {
		return t.fail("client_lost")
	}
	return true
}

// countsAsGuess says whether a refusal means the token was not one the client had a right to try: those count toward the
// lockout. A valid token refused later (a revoked sign-in, removed rights) is not a guess.
func countsAsGuess(reason string) bool {
	switch reason {
	case "malformed", "unknown", "expired", "used":
		return true
	}
	return false
}

func denialReason(err error) string {
	var d *Denied
	if errors.As(err, &d) {
		return d.Reason
	}
	return "internal"
}

// tunnelAuth redeems the token. The client's name is only known here, which is why the token is spent at this step and not at
// tunnel create (the plan's table put it there; the Broker interface takes the name).
func (t *tunnel) tunnelAuth(p TunnelAuth) bool {
	g := t.g
	ctx, cancel := context.WithTimeout(t.ctx, g.cfg.UpgradeToToken)
	defer cancel()
	tok := t.token
	t.token = ""
	sess, err := g.cfg.Broker.Redeem(ctx, tok, t.addr, p.ClientName)
	if err == nil {
		t.sess = sess
		sess.Watch(t.alive)
		var redir, idle uint32
		redir, idle, err = sess.Auth(ctx)
		if err == nil {
			g.lim.redeemed(t.key)
			g.stats.redeemed.Add(1)
			_ = t.w.SetReadDeadline(time.Now().Add(g.cfg.ClientLost))
			var idlePtr *uint32
			if t.caps&hvaccess.CapIdleTimeout != 0 {
				idlePtr = &idle
			}
			if t.write(EncodeTunnelAuthResponse(0, redir, idlePtr)) != nil {
				return t.fail("client_lost")
			}
			return true
		}
	}
	reason := denialReason(err)
	if countsAsGuess(reason) {
		g.lim.failed(t.key)
	}
	if reason == "unknown" {
		g.lim.unknownToken(t.key)
	}
	g.stats.denied.Add(1)
	_ = t.write(EncodeTunnelAuthResponse(DenialCode(reason), 0, nil))
	t.finish(closeReasonFor(reason))
	return false
}

// closeReasonFor maps a denial to a close reason of the contract for Session.Close.
func closeReasonFor(denial string) string {
	for _, c := range hvaccess.CloseReasons {
		if c.Reason == denial {
			return denial
		}
	}
	return "setup_timeout"
}

func (t *tunnel) channelCreate(p ChannelCreate) bool {
	g := t.g
	ctx, cancel := context.WithTimeout(t.ctx, g.cfg.AgentStreamWait+5*time.Second)
	defer cancel()
	conn, err := t.sess.Attach(ctx, p.Resources[0], p.Port)
	if err != nil {
		code := hvaccess.EProxyTsConnectFailed
		reason := "setup_timeout"
		var d *Denied
		if errors.As(err, &d) {
			code, reason = DenialCode(d.Reason), closeReasonFor(d.Reason)
		}
		g.stats.denied.Add(1)
		_ = t.write(EncodeChannelResponse(code))
		t.finish(reason)
		return false
	}
	t.conn = conn
	t.w.setLimit(hvaccess.NativeLimitReadLimitOpenBytes) // before the client may send its first DATA packet
	if t.write(EncodeChannelResponse(0)) != nil {
		return t.fail("client_lost")
	}
	t.pump.Add(1)
	go t.toClient()
	return true
}

func (t *tunnel) data(p Data) bool {
	if len(p.Payload) == 0 {
		return true
	}
	_ = t.conn.SetWriteDeadline(time.Now().Add(t.g.cfg.WriteDeadline))
	n, err := t.conn.Write(p.Payload)
	t.bytesIn.Add(int64(n))
	if err != nil {
		t.note(&t.trace.targetWriteErr, err)
		return t.fail("agent_stream_closed")
	}
	return true
}

// toClient copies the relay's bytes to the client as DATA packets of at most clientDataChunk bytes, in order: whatever one read
// returns (the agent's frames are up to 65,536 bytes) is split, never truncated or wrapped.
func (t *tunnel) toClient() {
	defer t.pump.Done()
	buf := make([]byte, 2*MaxDataPayload)
	for {
		n, err := t.conn.Read(buf)
		if n > 0 {
			for _, pkt := range AppendData(nil, buf[:n]) {
				// Counted before the write: a client that has the packet may answer, and close, before this goroutine would
				// have counted it, and the session's total is read when the close arrives. A packet not written is taken back.
				size := int64(len(pkt) - dataFixed)
				t.out.Add(size)
				if werr := t.write(pkt); werr != nil {
					t.out.Add(-size)
					t.finish("client_lost") // a slow client was recorded by write
					t.w.abort()
					return
				}
				t.trace.dataOut.Add(1)
				if size > t.trace.maxDataOut.Load() { // only this goroutine writes it
					t.trace.maxDataOut.Store(size)
				}
			}
		}
		if err != nil {
			status := uint32(statusGraceful)
			if !errors.Is(err, io.EOF) {
				status = statusTargetError
			}
			if t.finish("agent_stream_closed") == "agent_stream_closed" {
				t.note(&t.trace.targetReadErr, err)
				_ = t.write(EncodeClose(false, status))
				// Give the client a moment to answer; the main loop ends with whatever it sends or at this deadline.
				_ = t.w.SetReadDeadline(time.Now().Add(t.g.cfg.CloseGrace))
			}
			return
		}
	}
}

package relay

import (
	"context"
	"crypto/subtle"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"golang.org/x/time/rate"

	"github.com/paulmataruso/easyrmm/internal/guacproto"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

const writeWait = 10 * time.Second

// redeem checks and uses a ticket. The session must be the caller's own (web session and user), the ticket must match its
// stored hash (constant time), be at most 30 seconds old and not used before; using it clears the hash in the same
// statement, so two requests with one ticket cannot both pass. Every failure before the ownership check is "not found",
// so the answer tells a stranger nothing. The ticket is never logged or put in an error.
func (s *Service) redeem(ctx context.Context, c access.Caller, web, id uuid.UUID, ticket string) (*live, error) {
	if c.Principal == nil || ticket == "" || len(ticket) > 128 {
		return nil, apperr.NotFound()
	}
	l := s.get(id)
	if l == nil {
		return nil, s.closedAnswer(ctx, c, web, id)
	}
	if l.webSession != web || l.sess.OperatorID != c.Principal.UserID {
		return nil, apperr.NotFound()
	}
	want := hashText(ticket)
	ok := false
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var stored []byte
		if err := tx.QueryRow(ctx, `SELECT ticket_hash FROM hyperv_relay_sessions WHERE id = $1 AND state = 'pending' FOR UPDATE`, id).Scan(&stored); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return nil
			}
			return err
		}
		if len(stored) == 0 || subtle.ConstantTimeCompare(stored, want) != 1 {
			return nil
		}
		tag, err := tx.Exec(ctx, `UPDATE hyperv_relay_sessions SET ticket_hash = NULL WHERE id = $1 AND ticket_hash = $2
			AND created_at > now() - make_interval(secs => $3)`, id, stored, hvaccess.LimitTicketSeconds)
		ok = err == nil && tag.RowsAffected() == 1
		return err
	})
	if err != nil {
		return nil, err
	}
	if !ok {
		return nil, apperr.Conflict("ticket_invalid", "This link to the session has expired or was already used. Open the session again.")
	}
	return l, nil
}

// closedAnswer answers a stream request for a session that is not live. For the person who opened it, a session that was
// closed with a refusal code answers that code (so the dialog can say why); anything else is not found.
func (s *Service) closedAnswer(ctx context.Context, c access.Caller, web, id uuid.UUID) error {
	var reason *string
	var op, ws uuid.UUID
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT close_reason, operator_id, web_session_id FROM hyperv_relay_sessions WHERE id = $1 AND state = 'closed'`, id).Scan(&reason, &op, &ws)
	})
	if err != nil || reason == nil || op != c.Principal.UserID || ws != web {
		return apperr.NotFound()
	}
	if _, ok := hvaccess.Refusals[*reason]; ok {
		return Refusal(*reason)
	}
	return apperr.Conflict("session_closed", "The session has ended.")
}

// Browser serves the viewer's WebSocket for a session. The caller is the signed-in person and web their session; the ticket
// came in the query. It returns when the stream ends.
func (s *Service) Browser(w http.ResponseWriter, r *http.Request, c access.Caller, web, id uuid.UUID, ticket string) error {
	l, err := s.redeem(r.Context(), c, web, id, ticket)
	if err != nil {
		return err
	}
	// A browser always sends its page's Origin; a request with none is not the console. The upgrade then checks the Origin
	// names this server.
	if r.Header.Get("Origin") == "" {
		s.end(l, hvaccess.CloseProtocolViolation)
		return apperr.Forbidden()
	}
	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{Subprotocols: []string{hvaccess.SubprotocolBrowser}})
	if err != nil {
		s.end(l, hvaccess.CloseProtocolViolation)
		return nil // Accept has answered
	}
	if ws.Subprotocol() != hvaccess.SubprotocolBrowser {
		_ = ws.Close(websocket.StatusPolicyViolation, "this stream needs the "+hvaccess.SubprotocolBrowser+" subprotocol")
		s.end(l, hvaccess.CloseProtocolViolation)
		return nil
	}
	ws.SetReadLimit(guacproto.MaxMessage + 1024)
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		_ = ws.CloseNow()
		return nil
	}
	l.browser = ws
	l.mu.Unlock()
	s.wg.Add(1)
	defer s.wg.Done()
	s.serveBrowser(l, ws)
	return nil
}

// toBrowser is the queue of messages to the viewer. A viewer that lets more than 1 MiB pile up is cut off.
type toBrowser struct {
	ch     chan []byte
	queued atomic.Int64
}

func (l *live) send(q *toBrowser, b []byte) bool {
	if q.queued.Add(int64(len(b))) > hvaccess.LimitViewerQueueBytes {
		l.s.end(l, hvaccess.CloseSlowViewer)
		return false
	}
	select {
	case q.ch <- b:
		return true
	default:
		l.s.end(l, hvaccess.CloseSlowViewer)
		return false
	}
}

func (s *Service) serveBrowser(l *live, ws *websocket.Conn) {
	ctx := l.ctx
	defer s.end(l, hvaccess.CloseBrowserClosed)
	// The tunnel's own first message: its identifier.
	if ws.Write(ctx, websocket.MessageText, guacproto.Encode(guacproto.InternalOpcode, l.id.String())) != nil {
		return
	}
	// Wait for the host's agent to say its end is ready.
	wait := time.Duration(hvaccess.LimitSetupSeconds)*time.Second - s.now().Sub(time.Unix(0, l.created.Load()))
	select {
	case <-l.agentReady:
	case <-ctx.Done():
		return
	case <-time.After(max(wait, 0)):
		s.end(l, hvaccess.CloseSetupTimeout)
		return
	}
	guac, rd, err := s.connectGuacd(ctx, l)
	if err != nil {
		s.end(l, s.setupFailure(l, err))
		return
	}
	// The viewer leaving is the reason, not the connection to guacd that closes because of it.
	defer func() { s.end(l, hvaccess.CloseBrowserClosed); _ = guac.Close() }()
	l.dropCreds()
	if err := s.markOpen(ctx, l); err != nil {
		s.log.Error("hyperv relay: marking a session open failed", "session", l.id, "error", err)
		s.end(l, hvaccess.CloseSetupTimeout)
		return
	}
	q := &toBrowser{ch: make(chan []byte, 1024)}
	go s.writeBrowser(l, ws, q)
	go s.fromGuacd(l, rd, q)
	s.wg.Go(func() { s.keepGuacd(l, guac) })
	s.startPings(l)
	s.wg.Go(func() { s.watch(l) })
	s.fromBrowser(l, ws, guac, q)
}

// setupFailure maps an error before the session is open to the code the viewer shows.
func (s *Service) setupFailure(l *live, err error) string {
	if ge, ok := guacdAsError(err); ok {
		return mapGuacdError(l.sess.Kind, ge)
	}
	if l.isClosed() {
		return hvaccess.CloseBrowserClosed
	}
	s.log.Warn("hyperv relay: guacd could not start a session", "session", l.id, "error", err.Error())
	return hvaccess.CloseSetupTimeout
}

func (s *Service) markOpen(ctx context.Context, l *live) error {
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE hyperv_relay_sessions SET state = 'open', opened_at = now(), last_ping_at = now() WHERE id = $1 AND state = 'pending'`, l.id)
		if err == nil && tag.RowsAffected() != 1 {
			return errors.New("the session is no longer pending")
		}
		return err
	})
	if err == nil {
		l.mu.Lock()
		l.opened = true
		l.mu.Unlock()
		now := s.now().UnixNano()
		l.activity.Store(now)
	}
	return err
}

// writeBrowser sends the queue to the viewer.
func (s *Service) writeBrowser(l *live, ws *websocket.Conn, q *toBrowser) {
	for {
		select {
		case <-l.ctx.Done():
			return
		case b := <-q.ch:
			q.queued.Add(-int64(len(b)))
			wctx, cancel := context.WithTimeout(l.ctx, writeWait)
			err := ws.Write(wctx, websocket.MessageText, b)
			cancel()
			if err != nil {
				s.end(l, hvaccess.CloseBrowserClosed)
				return
			}
		}
	}
}

// fromGuacd carries guacd's instructions to the viewer, whole batches at a time, within the session's bandwidth.
func (s *Service) fromGuacd(l *live, rd *guacproto.Reader, q *toBrowser) {
	defer close(l.guacdDone)
	lim := rate.NewLimiter(hvaccess.LimitBytesPerSecond, hvaccess.LimitBytesPerSecond/2)
	for {
		batch, err := rd.Batch()
		if err != nil {
			if !l.isClosed() {
				s.end(l, hvaccess.CloseAgentStreamClosed)
			}
			return
		}
		if waitN(l.ctx, lim, len(batch)) != nil {
			return
		}
		out := append([]byte(nil), batch...)
		if ge, ok := guacproto.ErrorIn(batch); ok {
			l.send(q, out)
			time.Sleep(50 * time.Millisecond) // let the writer carry the error to the viewer first
			s.end(l, mapGuacdError(l.sess.Kind, ge))
			return
		}
		if !l.send(q, out) {
			return
		}
	}
}

// guacdKeepEvery is how often the server sends guacd a nop. guacd drops a client that sends it nothing for 15 seconds (error 776,
// "Aborted. See logs."): its user input thread reads with a 15 second timeout and any complete instruction resets it. The viewer's
// own ping (the tunnel's empty opcode) is answered here and never reaches guacd, and a viewer on an idle screen sends nothing
// else, so the server keeps guacd fed itself. nop is a Guacamole protocol instruction that does nothing (libguac's handler
// table lists it beside sync, key and mouse; guacd 1.6.0's libguac carries it, and the real-guacd test shows an idle session lives).
var guacdKeepEvery = newTunable(5 * time.Second)

// keepGuacd sends guacd a nop every few seconds for the life of the session.
func (s *Service) keepGuacd(l *live, guac net.Conn) {
	t := time.NewTicker(guacdKeepEvery.Get())
	defer t.Stop()
	nop := guacproto.Encode("nop")
	for {
		select {
		case <-l.ctx.Done():
			return
		case <-t.C:
		}
		_ = guac.SetWriteDeadline(time.Now().Add(writeWait))
		if _, err := guac.Write(nop); err != nil {
			return // the reader of the control connection ends the session
		}
	}
}

// waitN waits for n bytes of a limiter in chunks no larger than its burst.
func waitN(ctx context.Context, lim *rate.Limiter, n int) error {
	for n > 0 {
		k := min(n, lim.Burst())
		if err := lim.WaitN(ctx, k); err != nil {
			return err
		}
		n -= k
	}
	return nil
}

// mapGuacdError turns guacd's error instruction into a refusal code (the spike's table, plan section 4).
func mapGuacdError(kind string, e *guacproto.GuacdError) string {
	console := kind == hvaccess.KindConsole
	msg := strings.ToLower(e.Message)
	switch {
	case e.Status == 769 && strings.Contains(msg, "authentication"), e.Status == 523:
		if console {
			return "host_auth_failed"
		}
		return "guest_auth_failed"
	case e.Status == 769:
		if console {
			return "vm_not_running"
		}
		return hvaccess.CloseNotRDP
	case e.Status == 519:
		if console {
			return "no_host_path"
		}
		return hvaccess.CloseNotRDP
	}
	return hvaccess.CloseAgentStreamClosed
}

func guacdAsError(err error) (*guacproto.GuacdError, bool) { return guacproto.AsGuacdError(err) }

// fromBrowser reads the viewer's messages, passes the allowed ones to guacd and closes on anything else. Instructions with
// the tunnel's empty opcode are the library's own (its ping): the server answers them and they never reach guacd.
func (s *Service) fromBrowser(l *live, ws *websocket.Conn, guac net.Conn, q *toBrowser) {
	pol := guacproto.Policy{Clipboard: l.clipboard}
	lim := rate.NewLimiter(hvaccess.LimitBytesPerSecond, hvaccess.LimitBytesPerSecond/2)
	for {
		typ, msg, err := ws.Read(l.ctx)
		if err != nil {
			return
		}
		if typ != websocket.MessageText {
			s.end(l, hvaccess.CloseProtocolViolation)
			return
		}
		ins, err := guacproto.ParseAll(msg)
		if err != nil || len(msg) > guacproto.MaxMessage {
			s.end(l, hvaccess.CloseProtocolViolation)
			return
		}
		var fwd []byte
		for _, in := range ins {
			if in.Opcode == guacproto.InternalOpcode {
				if len(in.Args) > 0 && in.Args[0] == "ping" {
					l.send(q, in.Append(nil))
					continue
				}
				s.end(l, hvaccess.CloseProtocolViolation)
				return
			}
			if pol.Check(in) != nil {
				s.end(l, hvaccess.CloseProtocolViolation)
				return
			}
			switch in.Opcode {
			case "key", "mouse", "clipboard", "blob":
				l.activity.Store(s.now().UnixNano())
			}
			fwd = in.Append(fwd)
		}
		if len(fwd) == 0 {
			continue
		}
		if waitN(l.ctx, lim, len(fwd)) != nil {
			return
		}
		_ = guac.SetWriteDeadline(time.Now().Add(writeWait))
		if _, err := guac.Write(fwd); err != nil {
			s.end(l, hvaccess.CloseAgentStreamClosed)
			return
		}
	}
}

// connectGuacd opens the one-shot listener on the bridge gateway, starts guacd's connection to it, and returns guacd's
// control connection once its handshake is done and its RDP connection has arrived and been joined to the agent's stream.
// The listener exists only for this: it accepts one connection from guacd's own address and is closed at once (an
// unauthenticated guacd port must not leave a second door open on the host).
func (s *Service) connectGuacd(ctx context.Context, l *live) (net.Conn, *guacproto.Reader, error) {
	creds := l.takeCreds()
	if creds == nil {
		return nil, nil, errors.New("the credentials are gone")
	}
	defer creds.password.Zero() // the handshake's own copy
	st, err := s.Settings(ctx)
	if err != nil {
		return nil, nil, err
	}
	ln, port, err := s.listenOnce(st.BridgeRange)
	if err != nil {
		return nil, nil, err
	}
	accepted := make(chan net.Conn, 1)
	go func() {
		accepted <- acceptOne(ctx, ln, s.cfg.Guacd.Peer, time.Duration(hvaccess.LimitCredentialHoldSeconds)*time.Second)
	}()
	guac, err := s.dialGuacd(ctx)
	if err != nil {
		_ = ln.Close()
		return nil, nil, err
	}
	rd := guacproto.NewReader(guac)
	l.guacdUp.Store(true) // from here guacd's own reason for an end may be on its way (see endStream)
	params, required := l.guacParams(creds, s.cfg.Guacd.Gateway.String(), port)
	_ = guac.SetDeadline(time.Now().Add(time.Duration(hvaccess.LimitCredentialHoldSeconds) * time.Second))
	_, herr := guacproto.Handshake(guac, rd, "rdp", params, required, l.width, l.height, l.dpi)
	clear(params)
	if herr != nil {
		_ = ln.Close()
		_ = guac.Close()
		return nil, nil, herr
	}
	_ = guac.SetDeadline(time.Time{})
	raw := <-accepted
	if raw == nil {
		_ = guac.Close()
		return nil, nil, errors.New("guacd did not connect")
	}
	l.front.(*guacdFront).attach(raw)
	go s.toAgent(l, raw)
	return guac, rd, nil
}

func (s *Service) dialGuacd(ctx context.Context) (net.Conn, error) {
	if s.cfg.Guacd.Dial != nil {
		return s.cfg.Guacd.Dial(ctx)
	}
	var d net.Dialer
	dctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	return d.DialContext(dctx, "tcp", s.cfg.Guacd.Addr)
}

// listenOnce binds a random port of the range on the gateway address.
func (s *Service) listenOnce(rangeText string) (net.Listener, int, error) {
	lo, hi, err := portRange(rangeText)
	if err != nil {
		lo, hi, _ = portRange(DefaultBridgeRange)
	}
	var lc net.ListenConfig
	for range 32 {
		port := lo + randInt(hi-lo+1)
		ln, err := lc.Listen(context.Background(), "tcp", netip.AddrPortFrom(s.cfg.Guacd.Gateway, uint16(port)).String()) //nolint:gosec // port is at most 65535
		if err == nil {
			return ln, port, nil
		}
	}
	return nil, 0, errors.New("no free port in the bridge range")
}

// acceptOne takes the one connection from guacd's address and closes the listener. A connection from anywhere else is
// dropped and does not use up the single accept. It returns nil when nothing came in time.
func acceptOne(ctx context.Context, ln net.Listener, peer netip.Addr, d time.Duration) net.Conn {
	defer ln.Close()
	if tl, ok := ln.(*net.TCPListener); ok {
		_ = tl.SetDeadline(time.Now().Add(d))
	}
	stop := context.AfterFunc(ctx, func() { _ = ln.Close() })
	defer stop()
	for {
		c, err := ln.Accept()
		if err != nil {
			return nil
		}
		if peer.IsValid() {
			if ap, err := netip.ParseAddrPort(c.RemoteAddr().String()); err != nil || ap.Addr().Unmap() != peer.Unmap() {
				_ = c.Close()
				continue
			}
		}
		return c
	}
}

func (l *live) guacParams(c *heldCreds, host string, port int) (map[string][]byte, []string) {
	text := map[string]string{
		"hostname": host, "port": strconv.Itoa(port), "username": c.username, "domain": c.domain,
		"width": strconv.Itoa(l.width), "height": strconv.Itoa(l.height), "dpi": strconv.Itoa(l.dpi),
		"ignore-cert": "true", "disable-audio": "true", "enable-printing": "false", "enable-drive": "false", "enable-sftp": "false",
		"enable-wallpaper": "false", "enable-theming": "false", "enable-full-window-drag": "false", "enable-menu-animations": "false",
		"disable-copy": strconv.FormatBool(!l.clipboard), "disable-paste": strconv.FormatBool(!l.clipboard),
	}
	req := []string{"hostname", "port", "username", "password", "ignore-cert", "disable-audio", "enable-printing", "enable-drive", "disable-copy", "disable-paste", "security"}
	if l.sess.Kind == hvaccess.KindConsole {
		text["security"] = "vmconnect"
		text["preconnection-blob"] = l.sess.VMID
		if l.enhanced {
			// The enhanced session (host setting on, guest with Remote Desktop): the guest signs in and takes the display size the
			// session starts with, which is the viewer's. guacd's display-update does not resize a vmconnect session (measured on a
			// Windows Server 2025 host, ADR-0104), so no resize method is set and the viewer scales the display instead.
			text["preconnection-blob"] += hvaccess.PCBEnhancedSuffix
		}
		req = append(req, "preconnection-blob")
	} else {
		text["security"] = "any"
		text["resize-method"] = "display-update"
	}
	p := make(map[string][]byte, len(text)+1)
	for k, v := range text {
		p[k] = []byte(v)
	}
	p["password"] = c.password // the handshake's copy: connectGuacd zeroes it
	return p, req
}

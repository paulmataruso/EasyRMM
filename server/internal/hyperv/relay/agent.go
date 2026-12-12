package relay

import (
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"regexp"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"golang.org/x/time/rate"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

func randInt(n int) int {
	var b [4]byte
	_, _ = rand.Read(b[:])
	return int(binary.BigEndian.Uint32(b[:]) % uint32(n)) //nolint:gosec // n is small and positive
}

// Agent serves the host agent's outbound stream for a session. device is the signed device of the request; the token came
// in the header. The session must be this host's, still pending, and the token must match its stored hash (constant
// time), be at most 20 seconds old and unused: using it clears the hash in the same statement. It returns when the stream
// ends.
func (s *Service) Agent(w http.ResponseWriter, r *http.Request, device, id uuid.UUID, token string) error {
	l := s.get(id)
	if l == nil || l.sess.DeviceID != device || token == "" || len(token) > 128 {
		return apperr.NotFound()
	}
	want := hashText(token)
	ok := false
	err := s.db.InTx(r.Context(), database.System, func(tx pgx.Tx) error {
		var stored []byte
		if err := tx.QueryRow(r.Context(), `SELECT agent_token_hash FROM hyperv_relay_sessions WHERE id = $1 AND device_id = $2 AND state = 'pending' FOR UPDATE`, id, device).Scan(&stored); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return nil
			}
			return err
		}
		if len(stored) == 0 || subtle.ConstantTimeCompare(stored, want) != 1 {
			return nil
		}
		// The 45 seconds count from when the token was issued: the download for a browser session, the channel create for a native
		// one (agent_issued_at), because a native session may wait minutes between the two.
		tag, err := tx.Exec(r.Context(), `UPDATE hyperv_relay_sessions SET agent_token_hash = NULL WHERE id = $1 AND agent_token_hash = $2
			AND coalesce(agent_issued_at, created_at) > $3`, id, stored, s.now().Add(-hvaccess.LimitAgentTokenSeconds*time.Second))
		ok = err == nil && tag.RowsAffected() == 1
		return err
	})
	if err != nil {
		return err
	}
	if !ok {
		return apperr.NotFound()
	}
	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{Subprotocols: []string{hvaccess.SubprotocolAgent}, InsecureSkipVerify: true}) //nolint:gosec // an agent is not a browser: it sends no Origin, and the signed request and the token are its proof
	if err != nil {
		s.end(l, hvaccess.CloseAgentStreamClosed)
		return nil
	}
	if ws.Subprotocol() != hvaccess.SubprotocolAgent {
		_ = ws.Close(websocket.StatusPolicyViolation, "wrong subprotocol")
		s.end(l, hvaccess.CloseAgentStreamClosed)
		return nil
	}
	ws.SetReadLimit(64*1024 + 1024)
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		_ = ws.CloseNow()
		return nil
	}
	l.agent = ws
	l.mu.Unlock()
	s.wg.Add(1)
	defer s.wg.Done()
	s.serveAgent(l, ws)
	return nil
}

// serveAgent reads the agent's frames: control frames (ready, pong, close) as text and the target's bytes as binary, which
// go to guacd's RDP connection within the session's bandwidth.
func (s *Service) serveAgent(l *live, ws *websocket.Conn) {
	defer s.endStream(l)
	lim := rate.NewLimiter(hvaccess.LimitBytesPerSecond, hvaccess.LimitBytesPerSecond/2)
	for {
		typ, msg, err := ws.Read(l.ctx)
		if err != nil {
			// The agent's own end of a relay (pcb_mismatch, target_changed, not_rdp, ...) is its WebSocket close reason: the
			// agent's stream adapter sends no control frame for it. Only a reason of the contract counts; anything else is
			// the generic end below.
			var ce websocket.CloseError
			if errors.As(err, &ce) {
				if r := agentReason(ce.Reason); r != hvaccess.CloseAgentStreamClosed {
					s.end(l, r)
				}
			}
			return
		}
		if typ == websocket.MessageText {
			var f hvaccess.ControlFrame
			if json.Unmarshal(msg, &f) != nil {
				s.end(l, hvaccess.CloseProtocolViolation)
				return
			}
			switch f.T {
			case hvaccess.ControlReady:
				l.readyOnce.Do(func() { close(l.agentReady); s.deviceRDPChanged(l) })
			case hvaccess.ControlAccount:
				var a hvaccess.AccountFrame
				ok := json.Unmarshal(msg, &a) == nil && s.acceptAccount(l, &a)
				clear(msg) // the frame held the password
				a.Password.Zero()
				if !ok {
					s.end(l, hvaccess.CloseProtocolViolation)
					return
				}
			case hvaccess.ControlPong:
				l.lastPong.Store(time.Now().UnixNano())
				s.touchPing(l)
			case hvaccess.ControlClose:
				if r := agentReason(f.Reason); r != hvaccess.CloseAgentStreamClosed {
					s.end(l, r)
				} else {
					s.endStream(l)
				}
				return
			default:
				s.end(l, hvaccess.CloseProtocolViolation)
				return
			}
			continue
		}
		select {
		case <-l.front.Ready():
		case <-l.ctx.Done():
			return
		}
		if waitN(l.ctx, lim, len(msg)) != nil {
			return
		}
		front := l.front.Conn()
		wait := writeWait
		if l.front.Kind() == hvaccess.FrontNative {
			wait = nativeWriteWait.Get()
		}
		_ = front.SetWriteDeadline(time.Now().Add(wait))
		if _, err := front.Write(msg); err != nil {
			if l.front.Kind() == hvaccess.FrontNative {
				s.end(l, clientWriteReason(err))
			}
			return
		}
		l.bytesIn.Add(int64(len(msg)))
	}
}

// accountNamePattern is the name of a temporary account: the prefix the agent makes and 8 lower-case hex digits.
var accountNamePattern = regexp.MustCompile(`^EasyRMM-C-[0-9a-f]{8}$`)

// acceptAccount takes the temporary account's name and password from the agent's account frame and holds them in memory for
// guacd's handshake. It accepts one frame, only for a session opened for a temporary account, only before the agent said
// ready, and only a name and a password of the shapes the agent makes. The password is copied (the frame's own bytes are
// zeroed by the caller) and is never logged, stored or put in an error.
func (s *Service) acceptAccount(l *live, f *hvaccess.AccountFrame) bool {
	if l.sess.CredentialMode != hvaccess.CredentialModeTemporary || !accountNamePattern.MatchString(f.User) || len(f.Password) < 32 || len(f.Password) > 128 || !validPassword(f.Password) {
		return false
	}
	select {
	case <-l.agentReady:
		return false
	default:
	}
	l.mu.Lock()
	if l.account != "" {
		l.mu.Unlock()
		return false
	}
	l.account = f.User
	l.mu.Unlock()
	l.hold(&heldCreds{username: f.User, password: append(hvaccess.Secret(nil), f.Password...)}, time.Duration(hvaccess.LimitCredentialHoldSeconds)*time.Second)
	return true
}

// agentReason is the reason a close from the agent is recorded under: a close reason or a refusal code of the contract,
// and anything else is the agent closing the stream.
func agentReason(r string) string {
	if _, ok := hvaccess.CloseReasonFor(r); ok {
		return r
	}
	if _, ok := hvaccess.Refusals[r]; ok {
		return r
	}
	return hvaccess.CloseAgentStreamClosed
}

// toAgent carries guacd's RDP bytes to the agent.
func (s *Service) toAgent(l *live, raw io.Reader) {
	lim := rate.NewLimiter(hvaccess.LimitBytesPerSecond, hvaccess.LimitBytesPerSecond/2)
	buf := make([]byte, 32*1024)
	for {
		n, err := raw.Read(buf)
		if n > 0 {
			if waitN(l.ctx, lim, n) != nil {
				return
			}
			l.mu.Lock()
			ws := l.agent
			l.mu.Unlock()
			if ws == nil {
				return
			}
			wctx, cancel := context.WithTimeout(l.ctx, writeWait)
			werr := ws.Write(wctx, websocket.MessageBinary, buf[:n])
			cancel()
			if werr != nil {
				if !errors.Is(werr, context.DeadlineExceeded) {
					return // the stream is gone: its reader ends the session with the reason it saw
				}
				s.end(l, hvaccess.CloseAgentLost)
				return
			}
			l.bytesOut.Add(int64(n))
		}
		if err != nil {
			if !l.isClosed() {
				if l.front.Kind() == hvaccess.FrontNative {
					s.end(l, hvaccess.CloseClientClosed) // the client's side of the pipe ended without a reason from the gateway
				} else {
					s.endStream(l)
				}
			}
			return
		}
	}
}

// pingInterval and lostAfter are the server's ping every 10 seconds and the wait for the answer; variables so a test can
// shorten them. The agent's watchdog (45 s) is more than four pings, so it never trips before a lost ping does.
var (
	pingInterval = newTunable(hvaccess.LimitPingSeconds * time.Second)
	lostAfter    = newTunable((hvaccess.LimitPingSeconds + hvaccess.LimitServerLostSeconds) * time.Second)
)

// tunable is a duration a test may change while sessions of an earlier test still run their loops, so it is read and written
// atomically.
type tunable struct{ ns atomic.Int64 }

func newTunable(d time.Duration) *tunable {
	t := &tunable{}
	t.ns.Store(int64(d))
	return t
}

// Get is the current value.
func (t *tunable) Get() time.Duration { return time.Duration(t.ns.Load()) }

// Set changes it.
func (t *tunable) Set(d time.Duration) { t.ns.Store(int64(d)) }

// pingAgent pings the agent when the stream starts and then every 10 seconds, and ends a session whose agent has not answered
// within 15 seconds after a ping was due. The first ping at once starts the agent's watchdog clock from a real ping.
func (s *Service) pingAgent(l *live) {
	t := time.NewTicker(pingInterval.Get())
	defer t.Stop()
	ping, _ := json.Marshal(hvaccess.ControlFrame{T: hvaccess.ControlPing})
	l.lastPong.Store(time.Now().UnixNano()) // the clock for the answer starts with the stream, not with the open request
	for first := true; ; first = false {
		if !first {
			select {
			case <-l.ctx.Done():
				return
			case <-t.C:
			}
		}
		l.mu.Lock()
		ws := l.agent
		l.mu.Unlock()
		if ws == nil {
			return
		}
		wctx, cancel := context.WithTimeout(l.ctx, writeWait)
		err := ws.Write(wctx, websocket.MessageText, ping)
		cancel()
		if err != nil && !errors.Is(err, context.DeadlineExceeded) {
			return // the stream is already gone: the reader of the stream ends the session with the reason it saw (closed, or the agent's own)
		}
		if err != nil || time.Since(time.Unix(0, l.lastPong.Load())) > lostAfter.Get() {
			s.end(l, hvaccess.CloseAgentLost)
			return
		}
	}
}

// touchPing records the agent's last answer on the row.
func (s *Service) touchPing(l *live) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_ = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE hyperv_relay_sessions SET last_ping_at = now() WHERE id = $1 AND state <> 'closed'`, l.id)
		return err
	})
}

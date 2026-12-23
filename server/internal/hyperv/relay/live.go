package relay

import (
	"context"
	"encoding/json"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// heldCreds is a credential in memory between the open and guacd's handshake. The password is zeroed when the handshake
// has used it, or after at most 20 seconds.
type heldCreds struct {
	domain, username string
	password         hvaccess.Secret
	timer            *time.Timer
}

// live is a session the server holds in memory: its two ends and what runs between them.
type live struct {
	s          *Service
	id         uuid.UUID
	sess       Session
	host       string
	webSession uuid.UUID
	clipboard  bool
	width      int
	height     int
	dpi        int
	enhanced   bool // a console asked for the host's enhanced session (the VM ID and the contract's suffix in the pre-connection string)

	ctx    context.Context
	cancel context.CancelFunc

	mu      sync.Mutex
	creds   *heldCreds
	account string // the temporary account's name, once the agent has sent it
	agent   *websocket.Conn
	browser *websocket.Conn
	closed  bool
	opened  bool
	// dlAddress is the address the native download came from (empty for a browser session).
	dlAddress string
	// since is when a native session's file first connected: the longest time of a reconnected session counts from then.
	since time.Time

	// jobPushed says the host's relay_open (or the device's) was sent, so a session that ends before its agent attached has a job
	// to stand down. A browser session pushes at open; a native one at channel create.
	jobPushed atomic.Bool
	// pinging says the server's pings to the agent have been started (a native console with a temporary account starts them at the
	// download, the others at the channel create).
	pinging atomic.Bool

	agentReady chan struct{} // closed when the agent said ready
	readyOnce  sync.Once
	guacdDone  chan struct{} // closed when the reader of guacd's control connection has ended (it has then told its reason)
	guacdUp    atomic.Bool   // guacd's control connection exists, so its own reason for an end may still be on its way
	front      Front         // the client side: guacd's raw connection (browser) or the gateway's pipe (native)

	created           atomic.Int64 // unix nanoseconds the session was opened (the hard limit and the setup time count from it)
	bytesIn, bytesOut atomic.Int64 // from the target, and to it
	activity          atomic.Int64 // unix nanoseconds of the last key, pointer or clipboard input
	lastPong          atomic.Int64
	lastRights        atomic.Int64 // unix nanoseconds the operator's rights were last read (every NativeLimitRightsRecheckSeconds)
	poke              chan struct{}
}

func (s *Service) register(row *Session, host string, web uuid.UUID, clip bool, w, h, dpi int) *live {
	if w == 0 {
		w = defaultWidth
	}
	if h == 0 {
		h = defaultHeight
	}
	if dpi == 0 {
		dpi = defaultDPI
	}
	ctx, cancel := context.WithCancel(context.Background())
	var front Front = newGuacdFront()
	if row.Front == hvaccess.FrontNative {
		front = newPipeFront()
	}
	l := &live{s: s, id: row.ID, sess: *row, host: host, webSession: web, clipboard: clip, width: w, height: h, dpi: dpi, ctx: ctx, cancel: cancel,
		agentReady: make(chan struct{}), front: front, guacdDone: make(chan struct{}), poke: make(chan struct{}, 1)}
	now := s.now().UnixNano()
	l.created.Store(row.CreatedAt.UnixNano())
	l.lastRights.Store(now)
	l.activity.Store(now)
	l.lastPong.Store(time.Now().UnixNano())
	s.mu.Lock()
	if s.stopping {
		cancel()
	}
	s.live[row.ID] = l
	s.mu.Unlock()
	return l
}

func (s *Service) get(id uuid.UUID) *live {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.live[id]
}

// hold keeps the credentials for the handshake and zeroes them after d.
func (l *live) hold(c *heldCreds, d time.Duration) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		c.password.Zero()
		return
	}
	c.timer = time.AfterFunc(d, func() { l.dropCreds() })
	l.creds = c
}

// takeCreds hands the handshake its own copy of the credentials and stops the timer, so they are not zeroed under the handshake
// (it has a deadline of its own). The copy is made under the lock: a close that runs dropCreds meanwhile zeroes the held bytes, never
// the ones the handshake reads. The caller zeroes the copy when the handshake is done; dropCreds zeroes the held ones.
func (l *live) takeCreds() *heldCreds {
	l.mu.Lock()
	defer l.mu.Unlock()
	c := l.creds
	if c == nil {
		return nil
	}
	if c.timer != nil {
		c.timer.Stop()
	}
	return &heldCreds{domain: c.domain, username: c.username, password: append(hvaccess.Secret(nil), c.password...)}
}

// dropCreds zeroes and forgets the credentials.
func (l *live) dropCreds() {
	l.mu.Lock()
	defer l.mu.Unlock()
	if c := l.creds; c != nil {
		l.creds = nil
		if c.timer != nil {
			c.timer.Stop()
		}
		c.password.Zero()
	}
}

func (l *live) isClosed() bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.closed
}

// wsCode is the WebSocket close code the viewer sees for a reason. A refusal code (not a close reason) is 1008 with the code
// as its text, which the viewer shows as the contract's sentence.
func wsCode(reason string) websocket.StatusCode {
	if c, ok := hvaccess.CloseReasonFor(reason); ok {
		return websocket.StatusCode(c.WS)
	}
	return websocket.StatusPolicyViolation
}

// endByID ends a session that may only have a row (another server instance, or none): the row is closed either way.
func (s *Service) endByID(ctx context.Context, id uuid.UUID, reason string) {
	if l := s.get(id); l != nil {
		s.end(l, reason)
		return
	}
	s.closeRow(ctx, id, reason, nil)
}

// EndForDevices ends every open or pending session of the given devices with the reason device_moved: the sessions of a host
// (every kind, by the host's ID), a device RDP session (the device's own ID), and the sessions whose VM links a moved guest
// computer, because the guest's rights count for a console and a guest RDP session too. A device that moved to another
// organization must not keep a console or remote desktop session of the old one. Each end writes its close audit
// row (the row keeps the organization it was opened in, so the old organization's people see it). It is called after the move
// committed.
func (s *Service) EndForDevices(ctx context.Context, devices []uuid.UUID) {
	var ids []uuid.UUID
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT s.id FROM hyperv_relay_sessions s WHERE s.state <> 'closed' AND (s.device_id = ANY ($1)
			OR (s.vm_id IS NOT NULL AND EXISTS (SELECT 1 FROM hyperv_guests g WHERE g.host_device_id = s.device_id AND g.vm_id = lower(s.vm_id)
				AND g.link_state = 'linked' AND g.guest_device_id = ANY ($1))))`, devices)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				return err
			}
			ids = append(ids, id)
		}
		return rows.Err()
	})
	if err != nil {
		s.log.Error("hyperv relay: finding the sessions of a moved host failed", "error", err)
		return
	}
	for _, id := range ids {
		s.endByID(ctx, id, hvaccess.CloseDeviceMoved)
	}
}

// end closes a session once: both ends are told and closed, the credentials are zeroed, the row is written and the close is
// audited.
func (s *Service) end(l *live, reason string) {
	l.mu.Lock()
	if l.closed {
		l.mu.Unlock()
		return
	}
	l.closed = true
	agent, browser, wasOpen := l.agent, l.browser, l.opened
	l.mu.Unlock()
	l.dropCreds()
	select {
	case <-l.front.Ready():
		if c := l.front.Conn(); c != nil {
			_ = c.Close()
		}
	default:
	}
	// The ends are told why before the session's context ends: canceling a read closes a WebSocket without a word.
	var wg sync.WaitGroup
	if agent != nil {
		wg.Add(1)
		go func() {
			defer wg.Done()
			b, _ := json.Marshal(hvaccess.ControlFrame{T: hvaccess.ControlClose, Reason: reason})
			wctx, cancel := context.WithTimeout(context.Background(), time.Second)
			_ = agent.Write(wctx, websocket.MessageText, b)
			cancel()
			closeEnd(agent, websocket.StatusNormalClosure, reason)
		}()
	}
	if browser != nil {
		wg.Add(1)
		go func() {
			defer wg.Done()
			closeEnd(browser, wsCode(reason), reason)
		}()
	}
	wg.Wait()
	l.cancel()
	s.mu.Lock()
	delete(s.live, l.id)
	s.mu.Unlock()
	s.deviceRDPChanged(l)
	l.mu.Lock()
	account := l.account
	l.mu.Unlock()
	counts := &counts{in: l.bytesIn.Load(), out: l.bytesOut.Load(), account: account}
	s.closeRow(context.Background(), l.id, reason, counts)
	// After the row is closed, so that a reconnect finds its place free.
	if l.front.Kind() == hvaccess.FrontNative {
		s.native.tickets.Ended(l.id, reason)
	}
	// The agent never attached: its job may still be waiting, so ask it to stand down. Best effort.
	if agent == nil && !wasOpen && reason != "start_failed" && l.jobPushed.Load() {
		go s.stopRelay(l)
	}
}

// guacdReasonWait is how long a generic end waits for guacd's own error instruction (atomic so a test can change it while sessions run).
var guacdReasonWait = func() *atomic.Int64 { v := new(atomic.Int64); v.Store(int64(2 * time.Second)); return v }()

// endStream ends a session whose agent stream or RDP connection just went away. When the target refuses the sign-in it closes
// its connection at once, and guacd's error instruction (the real reason: the account is refused) follows a moment later, so
// the generic end waits for guacd's reader to finish before it records agent_stream_closed.
func (s *Service) endStream(l *live) {
	if l.guacdUp.Load() {
		select {
		case <-l.guacdDone:
		case <-l.ctx.Done():
		case <-time.After(time.Duration(guacdReasonWait.Load())):
		}
	}
	s.end(l, hvaccess.CloseAgentStreamClosed)
}

// closeEnd closes a WebSocket with a code and gives the peer two seconds to answer before the connection is dropped.
func closeEnd(ws *websocket.Conn, code websocket.StatusCode, reason string) {
	done := make(chan struct{})
	go func() { _ = ws.Close(code, reason); close(done) }()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		_ = ws.CloseNow()
	}
}

type counts struct {
	in, out int64
	// account is the temporary account's name (never its password), for the close audit row.
	account string
}

// stopRelay sends relay_close for a session whose agent never attached.
func (s *Service) stopRelay(l *live) {
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	_, closeAction := jobActions(l.sess.Kind)
	params := relayCloseParams(l.id)
	if err := s.jobs.Start(ctx, access.System("hyperv relay"), l.sess.DeviceID, closeAction, params); err != nil {
		s.log.Debug("hyperv relay: relay_close not sent", "error", err)
	}
}

// closeRow writes a session's end: its state, reason and byte counts, and the close audit record. It does nothing for a
// session that is already closed.
func (s *Service) closeRow(ctx context.Context, id uuid.UUID, reason string, n *counts) {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 15*time.Second)
	defer cancel()
	var closed *Session
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var in, out *int64
		if n != nil {
			in, out = &n.in, &n.out
		}
		var hostName string
		tag, err := tx.Query(ctx, `UPDATE hyperv_relay_sessions r SET state = 'closed', closed_at = now(), close_reason = $2, bytes_in = $3, bytes_out = $4,
				ticket_hash = NULL, agent_token_hash = NULL, gateway_token_hash = NULL
			FROM devices d WHERE r.id = $1 AND r.state <> 'closed' AND d.id = r.device_id RETURNING d.name`, id, reason, in, out)
		if err != nil {
			return err
		}
		if tag.Next() {
			err = tag.Scan(&hostName)
		} else {
			tag.Close()
			return tag.Err()
		}
		tag.Close()
		if err != nil {
			return err
		}
		x, err := s.loadSession(ctx, tx, id, uuid.Nil)
		if err != nil {
			return err
		}
		extra := map[string]any{"reason": reason}
		if x.OpenedAt != nil && x.ClosedAt != nil {
			extra["durationSeconds"] = int(x.ClosedAt.Sub(*x.OpenedAt).Seconds())
		}
		if n != nil {
			extra["bytesIn"], extra["bytesOut"] = n.in, n.out
			if n.account != "" {
				extra["temporaryAccount"] = n.account
			}
		}
		closed = x
		return s.writeAudit(ctx, tx, audit.SystemActor("hyperv relay"), closeAction(x.Kind), audit.Success, x, hostName, extra)
	})
	if err != nil {
		s.log.Error("hyperv relay: closing a session's row failed", "session", id, "error", err)
		return
	}
	if closed != nil && closed.Front == hvaccess.FrontNative && s.nativeClosed != nil {
		s.nativeClosed(ctx, *closed, reason)
	}
}

// End ends a session on request: the person who opened it (operator_ended), or anyone with hyperv.manage on the host
// (manage_ended). Ending is the safe direction, so it needs no step-up.
func (s *Service) End(ctx context.Context, c access.Caller, hostID, id uuid.UUID) error {
	h, err := s.host(ctx, c, hostID)
	if err != nil {
		return err
	}
	var x *Session
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var err error
		x, err = s.loadSession(ctx, tx, id, c.Principal.UserID)
		return err
	})
	if err != nil {
		return err
	}
	if x.DeviceID != h.id || x.State == hvaccess.RelayStateClosed {
		return apperr.NotFound()
	}
	reason := hvaccess.CloseOperatorEnded
	if !x.Mine {
		if !c.Can(rbac.PermHyperVManage, rbac.Site(h.org, h.site)) {
			return apperr.NotFound()
		}
		reason = hvaccess.CloseManageEnded
	}
	s.endByID(ctx, id, reason)
	return s.writeEndAudit(ctx, c, x, h.name, reason)
}

func (s *Service) writeEndAudit(ctx context.Context, c access.Caller, x *Session, host, reason string) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return s.writeAudit(ctx, tx, c.Actor, hvaccess.AuditSessionEnd, audit.Success, x, host, map[string]any{"reason": reason})
	})
}

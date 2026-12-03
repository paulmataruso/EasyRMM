package quickassist

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"golang.org/x/time/rate"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Audit actions of the Direct relay (ADR-0095).
const (
	ActionViewStart = "quickassist.view.start"
	ActionViewEnd   = "quickassist.view.end"
	// ActionFileUpload is a file the technician sent to the user's computer:
	// its name, size and the runner's answer (saved, refused or failed).
	ActionFileUpload = "quickassist.file.upload"
)

// The relay's limits. The server never decodes what it carries; it checks the
// framing and the sizes (qadirect.Check) and these rates.
const (
	// relayBytesPerSecond is the ceiling on the picture one session may send,
	// with a burst of relayBurst bytes. Over it the runner is slowed, not cut.
	relayBytesPerSecond = 16 << 20
	relayBurst          = 8 << 20
	// inputPerSecond is the ceiling on keys and pointer events a viewer sends.
	// Events over it are dropped; a viewer that keeps going is cut off.
	inputPerSecond = 300
	inputBurst     = 600
	inputDropLimit = 2000
	// writeWait is how long one write to either end may take; an end that is
	// slower than this is cut off.
	writeWait = 10 * time.Second
	// fileBytesPerSecond is the ceiling on the files a viewer sends.
	fileBytesPerSecond = 8 << 20
	fileBurst          = 4 << 20
	// recheckEvery is the safety net for the checks a change of the session
	// triggers at once.
	recheckEvery = 30 * time.Second
)

// touchEvery is how often the technician's use of the stream is recorded as
// the session's activity, which keeps it from the idle limit.
var touchEvery = 30 * time.Second

// peer is one end of a session's relay.
type peer struct {
	ws     *websocket.Conn
	cancel context.CancelFunc
	poke   chan struct{}
	bytes  atomic.Int64
}

func newPeer(ws *websocket.Conn, cancel context.CancelFunc) *peer {
	return &peer{ws: ws, cancel: cancel, poke: make(chan struct{}, 1)}
}

func (p *peer) write(ctx context.Context, msg []byte) error {
	ctx, cancel := context.WithTimeout(ctx, writeWait)
	defer cancel()
	return p.ws.Write(ctx, websocket.MessageBinary, msg)
}

// close ends the connection with a reason the other side can show.
func (p *peer) close(code websocket.StatusCode, reason string) {
	_ = p.ws.Close(code, reason)
	p.cancel()
}

// pair is one session's two ends. It exists only while an end is attached and
// is keyed by the session the server found in its own database, never by
// anything either end sent, so an end can reach no other session's stream.
type pair struct {
	runner, viewer *peer
	hello          []byte
	// meter counts the session's files and clipboard messages, for the
	// ceilings and the audit; it lives as long as an end is attached.
	meter *qadirect.Meter
}

// relay carries Direct sessions' streams.
type relay struct {
	mu sync.Mutex
	by map[uuid.UUID]*pair
}

func (r *relay) get(id uuid.UUID) *pair {
	if r.by == nil {
		r.by = map[uuid.UUID]*pair{}
	}
	p := r.by[id]
	if p == nil {
		p = &pair{meter: &qadirect.Meter{}}
		r.by[id] = p
	}
	return p
}

// attach makes p the session's runner or viewer end, closing one that was
// there, and returns the other end and the cached hello.
func (r *relay) attach(id uuid.UUID, p *peer, runner bool) (other *peer, hello []byte) {
	r.mu.Lock()
	pr := r.get(id)
	var old *peer
	if runner {
		old, pr.runner, pr.hello = pr.runner, p, nil
		other = pr.viewer
	} else {
		old, pr.viewer = pr.viewer, p
		other, hello = pr.runner, pr.hello
	}
	r.mu.Unlock()
	if old != nil {
		// Not waited for: the other end is closed by its own handler, and a close handshake can take seconds.
		go old.close(websocket.StatusPolicyViolation, "another connection took this session's stream")
	}
	return other, hello
}

// detach removes p when it is still an end of the session.
func (r *relay) detach(id uuid.UUID, p *peer) {
	r.mu.Lock()
	defer r.mu.Unlock()
	pr := r.by[id]
	if pr == nil {
		return
	}
	if pr.runner == p {
		pr.runner = nil
	}
	if pr.viewer == p {
		pr.viewer = nil
	}
	if pr.runner == nil && pr.viewer == nil {
		delete(r.by, id)
	}
}

// meterOf is the session's meter.
func (r *relay) meterOf(id uuid.UUID) *qadirect.Meter {
	r.mu.Lock()
	defer r.mu.Unlock()
	if pr := r.by[id]; pr != nil {
		return pr.meter
	}
	return &qadirect.Meter{}
}

// ends are the session's current ends.
func (r *relay) ends(id uuid.UUID) (runner, viewer *peer) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if pr := r.by[id]; pr != nil {
		return pr.runner, pr.viewer
	}
	return nil, nil
}

func (r *relay) setHello(id uuid.UUID, p *peer, hello []byte) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if pr := r.by[id]; pr != nil && pr.runner == p {
		pr.hello = hello
	}
}

// closeSession ends both ends of a session's stream; nothing flows after it.
func (r *relay) closeSession(id uuid.UUID, reason string) {
	r.mu.Lock()
	pr := r.by[id]
	delete(r.by, id)
	r.mu.Unlock()
	if pr == nil {
		return
	}
	for _, p := range []*peer{pr.runner, pr.viewer} {
		if p != nil {
			go p.close(websocket.StatusNormalClosure, reason) // not waited for: closeSession runs inside the ending transaction
		}
	}
}

// pokeSession makes the session's ends check the session again at once. A nil
// id is every session (the sweep).
func (r *relay) pokeSession(id uuid.UUID) {
	r.mu.Lock()
	defer r.mu.Unlock()
	for sid, pr := range r.by {
		if id != uuid.Nil && sid != id {
			continue
		}
		for _, p := range []*peer{pr.runner, pr.viewer} {
			if p != nil {
				select {
				case p.poke <- struct{}{}:
				default:
				}
			}
		}
	}
}

// watch runs onFail when check fails: at once on a change of the session, and
// every recheckEvery otherwise.
func (s *Service) watch(ctx context.Context, p *peer, check func(context.Context) error, onFail func()) {
	t := time.NewTicker(recheckEvery)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-p.poke:
		case <-t.C:
		}
		if err := check(ctx); err != nil {
			onFail()
			return
		}
	}
}

// directSession is the runner's own session, when it is active and uses
// Direct. The device is the one whose signed request this is.
func (s *Service) directSession(ctx context.Context, device uuid.UUID) (id, org uuid.UUID, err error) {
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var state, engine string
		if err := tx.QueryRow(ctx, `SELECT id, organization_id, state, engine FROM quick_assist_sessions WHERE device_id = $1`, device).Scan(&id, &org, &state, &engine); err != nil {
			return err
		}
		return directOpen(state, engine)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return id, org, apperr.NotFound()
	}
	return id, org, err
}

// directOpen says whether a session in that state and engine has a stream.
func directOpen(state, engine string) error {
	switch {
	case state != SessionActive:
		return apperr.Conflict("not_active", "The session is not active: nothing is shared before the technician accepts, and nothing after it ends.")
	case engine != EngineDirect:
		return apperr.Conflict("not_direct", "This session does not use the Direct engine.")
	}
	return nil
}

// viewerSession finds the session a technician may view: its organization's
// permission, the holder rule, and the session's state and engine.
func (s *Service) viewerSession(ctx context.Context, c access.Caller, id uuid.UUID) (*Session, error) {
	var out *Session
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		x, _, err := s.loadSession(ctx, tx, c, id)
		if err != nil {
			return err
		}
		if err := c.Require(rbac.PermQASession, rbac.Org(x.Organization)); err != nil {
			return err
		}
		if !devscope.Allowed(x.Organization) || !holder(c, x) {
			return apperr.Forbidden()
		}
		if err := directOpen(x.State, x.Engine); err != nil {
			return err
		}
		out = x
		return nil
	})
	return out, err
}

func acceptWS(w http.ResponseWriter, r *http.Request) (*websocket.Conn, bool) {
	ws, err := websocket.Accept(w, r, &websocket.AcceptOptions{Subprotocols: []string{qadirect.Subprotocol}}) // the same origin only
	if err != nil {
		return nil, false // Accept has answered
	}
	if ws.Subprotocol() != qadirect.Subprotocol {
		_ = ws.Close(websocket.StatusPolicyViolation, "this stream needs the "+qadirect.Subprotocol+" subprotocol")
		return nil, false
	}
	return ws, true
}

func ctrl(c qadirect.ViewerControl) []byte {
	b, _ := json.Marshal(c)
	return append([]byte{qadirect.TypeViewer}, b...)
}

// RunnerStream serves the runner's end of its session's relay: the device
// whose signed request this is, and only while its session is active and uses
// Direct. It returns when the stream ends.
func (s *Service) RunnerStream(w http.ResponseWriter, r *http.Request, device uuid.UUID) error {
	id, _, err := s.directSession(r.Context(), device)
	if err != nil {
		return err
	}
	ws, ok := acceptWS(w, r)
	if !ok {
		return nil
	}
	ws.SetReadLimit(qadirect.MaxFrame + 64)
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	p := newPeer(ws, cancel)
	viewer, _ := s.relay.attach(id, p, true)
	defer func() { s.relay.detach(id, p); _ = ws.CloseNow() }()
	if viewer != nil {
		_ = p.write(ctx, ctrl(qadirect.ViewerControl{Refresh: true}))
	}
	go s.watch(ctx, p, func(ctx context.Context) error {
		_, _, err := s.directSession(ctx, device)
		return err
	}, func() { s.relay.closeSession(id, "the session is no longer open") })
	limit := rate.NewLimiter(relayBytesPerSecond, relayBurst)
	meter := s.relay.meterOf(id)
	for {
		typ, msg, err := ws.Read(ctx)
		if err != nil {
			return nil
		}
		if typ != websocket.MessageBinary || qadirect.Check(qadirect.FromRunner, msg) != nil {
			p.close(websocket.StatusPolicyViolation, "a message the relay does not carry")
			return nil
		}
		if ack := meter.RunnerMessage(msg); ack != nil {
			s.auditFile(ctx, id, ack)
		}
		if limit.WaitN(ctx, len(msg)) != nil {
			return nil
		}
		if msg[0] == qadirect.TypeHello {
			s.relay.setHello(id, p, msg)
		}
		if _, v := s.relay.ends(id); v != nil {
			if v.write(ctx, msg) != nil {
				v.close(websocket.StatusGoingAway, "too slow")
				continue
			}
			v.bytes.Add(int64(len(msg)))
		}
	}
}

// ViewerStream serves the technician's end: the console's WebSocket for a
// session, only for who may hold it, and only while it is active and uses
// Direct. It returns when the stream ends.
func (s *Service) ViewerStream(w http.ResponseWriter, r *http.Request, c access.Caller, id uuid.UUID) error {
	x, err := s.viewerSession(r.Context(), c, id)
	if err != nil {
		return err
	}
	ws, ok := acceptWS(w, r)
	if !ok {
		return nil
	}
	ws.SetReadLimit(qadirect.MaxClip + 64) // the largest a viewer sends is a clipboard text
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	p := newPeer(ws, cancel)
	runner, hello := s.relay.attach(id, p, false)
	_ = s.auditView(ctx, c, x, ActionViewStart, nil)
	meter := s.relay.meterOf(id)
	defer func() {
		s.relay.detach(id, p)
		// With nobody viewing, the runner stops capturing.
		if rn, v := s.relay.ends(id); rn != nil && v == nil {
			_ = rn.write(context.WithoutCancel(ctx), ctrl(qadirect.ViewerControl{Pause: true}))
		}
		_ = ws.CloseNow()
		_ = s.auditView(context.WithoutCancel(ctx), c, x, ActionViewEnd, withTotals(meter, map[string]any{"bytes": p.bytes.Load()}))
	}()
	if hello != nil {
		_ = p.write(ctx, hello)
	}
	if runner != nil {
		_ = runner.write(ctx, ctrl(qadirect.ViewerControl{Refresh: true}))
	}
	// A viewer that lost the holder rule (a takeover) leaves alone; the
	// session and its runner go on for the new holder.
	go s.watch(ctx, p, func(ctx context.Context) error {
		_, err := s.viewerSession(ctx, c, id)
		return err
	}, func() { p.close(websocket.StatusPolicyViolation, "this session is no longer yours to view") })
	limit := rate.NewLimiter(inputPerSecond, inputBurst)
	files := rate.NewLimiter(fileBytesPerSecond, fileBurst)
	dropped := 0
	var touched time.Time
	touch := func() {
		// A technician who is working on the computer is not idle: without
		// this a session that uses the Direct stream would end as "idle"
		// after the limit, however busy it was.
		if x.DeviceID != nil && time.Since(touched) >= touchEvery {
			touched = time.Now()
			_ = s.TouchSession(ctx, *x.DeviceID)
		}
	}
	touch() // attaching is use
	for {
		typ, msg, err := ws.Read(ctx)
		if err != nil {
			return nil
		}
		if typ != websocket.MessageBinary || qadirect.Check(qadirect.FromViewer, msg) != nil {
			p.close(websocket.StatusPolicyViolation, "a message the relay does not carry")
			return nil
		}
		touch()
		if msg[0] == qadirect.TypeFile {
			// Files have a ceiling of their own, in bytes, and none of the
			// input's; the meter holds the per-file and per-session ceilings.
			if _, err := meter.ViewerMessage(msg); err != nil {
				p.close(websocket.StatusPolicyViolation, "a file the relay does not carry")
				return nil
			}
			if files.WaitN(ctx, len(msg)) != nil {
				return nil
			}
			if rn, _ := s.relay.ends(id); rn != nil && rn.write(ctx, msg) != nil {
				rn.close(websocket.StatusGoingAway, "too slow")
			}
			continue
		}
		if msg[0] == qadirect.TypeClipSet {
			_, _ = meter.ViewerMessage(msg)
		}
		if !limit.Allow() {
			if dropped++; dropped > inputDropLimit {
				p.close(websocket.StatusPolicyViolation, "too many events")
				return nil
			}
			continue
		}
		if rn, _ := s.relay.ends(id); rn != nil {
			if rn.write(ctx, msg) != nil {
				rn.close(websocket.StatusGoingAway, "too slow")
			}
		}
	}
}

// withTotals adds the session's file and clipboard counts to an audit line.
func withTotals(m *qadirect.Meter, extra map[string]any) map[string]any {
	for k, v := range m.Totals() {
		extra[k] = v
	}
	return extra
}

// auditFile writes the runner's answer about a file the technician sent. The
// session is the one found in the database for this stream, so the line names
// the correct organization and device.
func (s *Service) auditFile(ctx context.Context, id uuid.UUID, a *qadirect.Ack) {
	_ = s.db.InTx(context.WithoutCancel(ctx), database.System, func(tx pgx.Tx) error {
		var org, device uuid.UUID
		if err := tx.QueryRow(ctx, `SELECT organization_id, device_id FROM quick_assist_sessions WHERE id = $1`, id).Scan(&org, &device); err != nil {
			return err
		}
		outcome := audit.Success
		if a.State != "saved" {
			outcome = audit.Failure
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor:  audit.Actor{Type: audit.ActorAgent, ID: device, Label: "quick assist runner"},
			Action: ActionFileUpload, OrganizationID: org, DeviceID: device, TargetType: "quick_assist_session", TargetID: id.String(),
			Outcome: outcome, Details: map[string]any{"name": a.Name, "bytes": a.Bytes, "state": a.State, "detail": clean(a.Detail, 200)},
		})
	})
}

func (s *Service) auditView(ctx context.Context, c access.Caller, x *Session, action string, extra map[string]any) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return s.audit.Write(ctx, tx, s.sessionEvent(c.Actor, x, action, audit.Success, extra))
	})
}

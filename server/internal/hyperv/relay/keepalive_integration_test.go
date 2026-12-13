//go:build integration

package relay

import (
	"context"
	"encoding/binary"
	"encoding/json"
	"net"
	"net/http"
	"net/netip"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf16"

	"github.com/coder/websocket"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/agent/hvrelay"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// pcbPDU is the console's one pre-connection PDU for a VM, as guacd's FreeRDP sends it.
func pcbPDU(id string) []byte {
	u := utf16.Encode([]rune(id + "\x00"))
	b := make([]byte, 18+2*len(u))
	binary.LittleEndian.PutUint32(b, uint32(len(b)))
	binary.LittleEndian.PutUint32(b[8:], 2)
	binary.LittleEndian.PutUint16(b[16:], uint16(len(u)))
	for i, c := range u {
		binary.LittleEndian.PutUint16(b[18+2*i:], c)
	}
	return b
}

// runningHost is the host of a VM that is running, for the real agent relay.
type runningHost struct{ vm string }

func (h runningHost) Snapshot(context.Context, string) (hvrelay.Snapshot, error) {
	return hvrelay.Snapshot{VM: &hvrelay.VM{ID: h.vm, Name: "web-1", State: "Running"}}, nil
}
func (runningHost) Neighbors(context.Context) ([]hvrelay.Neighbor, error) { return nil, nil }
func (runningHost) Resolve(context.Context, netip.Addr, netip.Addr)       {}

// wsStream is the agent's stream over a WebSocket, as the agent's own adapter makes it.
type wsStream struct {
	c    *websocket.Conn
	once sync.Once
}

func (s *wsStream) Read(ctx context.Context) (bool, []byte, error) {
	typ, p, err := s.c.Read(ctx)
	return typ == websocket.MessageText, p, err
}

func (s *wsStream) Write(ctx context.Context, text bool, p []byte) error {
	typ := websocket.MessageBinary
	if text {
		typ = websocket.MessageText
	}
	return s.c.Write(ctx, typ, p)
}

func (s *wsStream) Close(reason string) {
	s.once.Do(func() {
		code := websocket.StatusNormalClosure
		if r, ok := hvaccess.CloseReasonFor(reason); ok {
			code = websocket.StatusCode(r.WS) //nolint:gosec // the contract's table
		}
		_ = s.c.Close(code, reason)
	})
}

// startRealAgent runs the agent's own relay code (agent/hvrelay) for an opened console, against this server's real agent stream. The
// console's target is a local listener that takes every byte and says nothing, as VMMS does for a quiet screen.
func (e *env) startRealAgent(o *openedSession, watchdog time.Duration) {
	e.t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		e.t.Fatal(err)
	}
	e.t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go func() {
				defer c.Close()
				buf := make([]byte, 4096)
				for {
					if _, err := c.Read(buf); err != nil {
						return
					}
				}
			}()
		}
	}()
	ctx, cancel := context.WithCancel(context.Background())
	e.t.Cleanup(cancel)
	m := hvrelay.NewManager(ctx, hvrelay.Config{
		Host: runningHost{vm: o.p.VMID},
		DialTarget: func(ctx context.Context, _ netip.Addr, _ string, _ netip.AddrPort) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "tcp", ln.Addr().String())
		},
		Dial: func(ctx context.Context, session string, token []byte) (hvrelay.Stream, error) {
			h := http.Header{}
			h.Set(hvaccess.AgentTokenHeader, string(token))
			ws, resp, err := websocket.Dial(ctx, e.wsURL("/agent/"+session), &websocket.DialOptions{Subprotocols: []string{hvaccess.SubprotocolAgent}, HTTPHeader: h})
			closeBody(resp)
			if err != nil {
				return nil, err
			}
			ws.SetReadLimit(1 << 20)
			return &wsStream{c: ws}, nil
		},
		Tick: 20 * time.Millisecond, Watchdog: watchdog,
	})
	_, ref := m.Open(ctx, hvaccess.RelayOpenParams{SessionID: o.p.SessionID, Kind: o.p.Kind, VMID: o.p.VMID, StreamURL: o.p.StreamURL, Token: hvaccess.Secret(o.token)})
	if ref != nil {
		e.t.Fatalf("the agent refused: %s", ref.Code)
	}
}

// The rc.32 cut: every session died at 30 s because the agent's watchdog (30 s) ran out before the server's first ping (30 s after
// guacd connected). Here the real server relay and the real agent relay run with the contract's ratios at one hundredth of the
// time (a ping every 100 ms where the server pings every 10 s, the agent's watchdog 4.5 pings, as 45 s is): 3 seconds are five
// minutes, thirty pings. The session must stay up the whole time, and guacd must be fed a nop every few seconds so that its own
// 15 second silence timeout (error 776 on an idle screen) never comes.
func TestSessionOutlivesTheOldLimits(t *testing.T) {
	oldP, oldL, oldK := pingInterval.Get(), lostAfter.Get(), guacdKeepEvery.Get()
	pingInterval.Set(100 * time.Millisecond)
	lostAfter.Set(300 * time.Millisecond)
	guacdKeepEvery.Set(100 * time.Millisecond)
	t.Cleanup(func() { pingInterval.Set(oldP); lostAfter.Set(oldL); guacdKeepEvery.Set(oldK) })
	wantWatchdog := time.Duration(int64(pingInterval.Get()) * hvaccess.LimitAgentWatchdogSeconds / hvaccess.LimitPingSeconds)

	e := newEnv(t)
	e.guacd.hello = pcbPDU(e.vm)
	o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
	e.startRealAgent(o, wantWatchdog)
	e.as(e.admin)
	br, resp, err := e.dialBrowser(o.res.SessionID, o.res.Ticket, e.srv.URL)
	closeBody(resp)
	if err != nil {
		t.Fatal(err)
	}
	_ = br.next(t)
	recvWithin(t, e.guacd.conns, "guacd's RDP connection")

	var nops atomic.Int64
	stop := make(chan struct{})
	t.Cleanup(func() { close(stop) })
	go func() {
		for {
			select {
			case in := <-e.guacd.instructions:
				if in.Opcode == "nop" {
					nops.Add(1)
				}
			case <-stop:
				return
			}
		}
	}()
	// The viewer sends nothing but its own ping, as an idle screen does; the frames it is sent are read and dropped.
	go func() {
		for range br.frames {
		}
	}()
	end := time.Now().Add(3 * time.Second)
	for time.Now().Before(end) {
		if st, reason := e.sessionRow(o.res.SessionID); st != "pending" && st != "open" {
			t.Fatalf("the session ended after %s: %s %v", 3*time.Second-time.Until(end), st, reason)
		}
		time.Sleep(100 * time.Millisecond)
	}
	if st, _ := e.sessionRow(o.res.SessionID); st != "open" {
		t.Fatalf("state %s", st)
	}
	// guacd was fed through the whole time: at least one nop in every 5 s of the real clock is one in every 50 ms here, so ask for most.
	if n := nops.Load(); n < 20 {
		t.Errorf("guacd received %d nop instructions in 3 s", n)
	}
	var ping *time.Time
	_ = e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT last_ping_at FROM hyperv_relay_sessions WHERE id = $1`, o.res.SessionID).Scan(&ping)
	})
	if ping == nil || time.Since(*ping) > time.Second {
		t.Errorf("the agent's last answer is %v", ping)
	}
}

// When the target refuses the account it closes its connection, the agent ends the stream, and guacd's error instruction
// follows a moment later. The row must say why guacd said, not that the agent's stream closed (the proof's C2).
func TestGuacdReasonBeatsTheAgentClosing(t *testing.T) {
	e := newEnv(t)
	e.guacd.errorAfterMsg, e.guacd.errorAfterStatus, e.guacd.errorDelay = "Forcibly disconnected", "523", 400*time.Millisecond
	o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
	br, ag := e.connect(e.admin, o)
	recvWithin(t, e.guacd.conns, "RDP")
	ag.control(t, hvaccess.ControlFrame{T: hvaccess.ControlClose}) // the agent's generic close, a moment before guacd's error
	if r := e.waitClosed(o.res.SessionID); r != "host_auth_failed" {
		t.Errorf("reason %s", r)
	}
	if _, reason := br.closeCode(t); reason != "host_auth_failed" {
		t.Errorf("the viewer was told %q", reason)
	}
	// With no guacd error behind it, a generic close is still recorded, and without the full wait.
	old := guacdReasonWait.Load()
	guacdReasonWait.Store(int64(200 * time.Millisecond))
	t.Cleanup(func() { guacdReasonWait.Store(old) })
	e.guacd.errorAfterMsg, e.guacd.errorAfterStatus = "", ""
	o = e.open(e.admin, e.consoleIn(e.vm, e.admin))
	_, ag = e.connect(e.admin, o)
	recvWithin(t, e.guacd.conns, "RDP")
	ag.control(t, hvaccess.ControlFrame{T: hvaccess.ControlClose})
	if r := e.waitClosed(o.res.SessionID); r != hvaccess.CloseAgentStreamClosed {
		t.Errorf("reason %s", r)
	}
}

// A guest address the host's own console_info rules out is refused by the server, before any job exists: the host's LAN address
// and the internal switch's address (the proof's R2 note), and any address the host did not find for the VM.
func TestGuestAddressMustBeTheVMs(t *testing.T) {
	e := newEnv(t)
	e.ownFacts = true
	facts, _ := json.Marshal(map[string]any{
		"addresses":      []string{"2602:f7e3:0:3:ba78:8463:a82d:b2e", "10.77.0.1", "172.16.0.85"},
		"guestAddresses": []string{"10.77.0.11"},
	})
	key, err := consoleInfoKey(e.vm)
	if err != nil {
		t.Fatal(err)
	}
	e.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, data) VALUES ($1, 'hyperv', 'hyperv.console_info', $2, now(), $3)
		ON CONFLICT (device_id, action, params_hash) DO UPDATE SET data = EXCLUDED.data, taken_at = now()`, e.host, key, facts)
	for _, addr := range []string{"172.16.0.85", "10.77.0.1", "2602:f7e3:0:3:ba78:8463:a82d:b2e", "10.77.0.50"} {
		if _, err := e.svc.Open(e.ctx, e.admin.caller, e.guestIn(e.vm, e.admin, addr)); !isStatus(err, apperr.KindConflict, "target_not_vm_address") {
			t.Errorf("%s: %v", addr, err)
		}
	}
	if _, err := e.svc.Open(e.ctx, e.admin.caller, e.guestIn(e.vm, e.admin, "10.77.0.11")); err != nil {
		t.Errorf("the VM's own address: %v", err)
	}
	// The host found no address for the VM (its adapter is disabled): the answer is address_unknown at once, not a wait for the
	// session's 30 second setup timeout.
	facts, _ = json.Marshal(map[string]any{"addresses": []string{"172.16.0.85"}, "guestAddresses": []string{}})
	e.exec(`UPDATE windows_module_snapshots SET data = $2 WHERE device_id = $1 AND action = 'hyperv.console_info'`, e.host, facts)
	start := time.Now()
	if _, err := e.svc.Open(e.ctx, e.admin.caller, e.guestIn(e.vm, e.admin, "10.77.0.11")); !isStatus(err, apperr.KindConflict, "address_unknown") {
		t.Errorf("no address found: %v", err)
	}
	if time.Since(start) > 2*time.Second {
		t.Errorf("the refusal took %s", time.Since(start))
	}
	// Facts older than ten minutes decide nothing, so the open is refused until the host's facts are read again (the dialog does that and
	// tries once more): the server never lets an address through on no facts.
	e.exec(`UPDATE windows_module_snapshots SET taken_at = now() - interval '11 minutes' WHERE device_id = $1 AND action = 'hyperv.console_info'`, e.host)
	if _, err := e.svc.Open(e.ctx, e.admin.caller, e.guestIn(e.vm, e.admin, "172.16.0.85")); !isStatus(err, apperr.KindConflict, "console_info_needed") {
		t.Errorf("old facts: %v", err)
	}
	e.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.console_info'`, e.host)
	if _, err := e.svc.Open(e.ctx, e.admin.caller, e.guestIn(e.vm, e.admin, "10.77.0.11")); !isStatus(err, apperr.KindConflict, "console_info_needed") {
		t.Errorf("no facts: %v", err)
	}
}

// A console is the enhanced session only when the host's own latest console_info says its enhanced session mode is on and was
// read just now; the viewer can ask for the basic one (Basic) and gets it. Whatever the case, the answer names the mode.
func TestConsoleModeFollowsHostSetting(t *testing.T) {
	e := newEnv(t)
	key, err := consoleInfoKey(e.vm)
	if err != nil {
		t.Fatal(err)
	}
	seed := func(enhanced bool, age string) {
		facts, _ := json.Marshal(map[string]any{"addresses": []string{"172.16.0.85"}, "enhancedMode": enhanced})
		e.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, data) VALUES ($1, 'hyperv', 'hyperv.console_info', $2, now() - $4::interval, $3)
			ON CONFLICT (device_id, action, params_hash) DO UPDATE SET data = EXCLUDED.data, taken_at = EXCLUDED.taken_at`, e.host, key, facts, age)
	}
	open := func(basic bool) *OpenResult {
		t.Helper()
		in := e.consoleIn(e.vm, e.admin)
		in.Basic = basic
		res, err := e.svc.Open(e.ctx, e.admin.caller, in)
		if err != nil {
			t.Fatal(err)
		}
		return res
	}
	e.exec(`DELETE FROM windows_module_snapshots WHERE device_id = $1 AND action = 'hyperv.console_info'`, e.host)
	if r := open(false); r.Mode != ModeBasic {
		t.Errorf("no facts: %q", r.Mode)
	}
	seed(false, "0 seconds")
	if r := open(false); r.Mode != ModeBasic {
		t.Errorf("setting off: %q", r.Mode)
	}
	seed(true, "0 seconds")
	r := open(false)
	if r.Mode != ModeEnhanced {
		t.Errorf("setting on: %q", r.Mode)
	}
	if l := e.svc.get(r.SessionID); l == nil || !l.enhanced {
		t.Error("the live session does not carry the mode")
	}
	if r := open(true); r.Mode != ModeBasic {
		t.Errorf("asked for basic: %q", r.Mode)
	}
	seed(true, "5 minutes")
	if r := open(false); r.Mode != ModeBasic {
		t.Errorf("old facts: %q", r.Mode)
	}
}

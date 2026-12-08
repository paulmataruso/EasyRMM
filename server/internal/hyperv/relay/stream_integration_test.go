//go:build integration

// A WebSocket dial answers with a response whose body is already empty (the library closes the upgrade), so there is nothing to close.
//
//nolint:bodyclose
package relay

import (
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/guacproto"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// The whole path of a console: open, the agent's stream, the viewer's stream with its ticket, guacd's handshake with the
// credentials, bytes both ways, and the close.
func TestConsoleEndToEnd(t *testing.T) {
	e := newEnv(t)
	in := e.consoleIn(e.vm, e.admin)
	pw := in.Credential.Password
	o := e.open(e.admin, in)
	j, _ := e.jobs.last(hvaccess.ActionRelayOpen)
	if j.device != e.host || j.caller.Principal.UserID != e.admin.id {
		t.Errorf("the job is the operator's own, on the host: %+v", j)
	}
	if strings.Contains(string(j.params), "hunter2") || o.p.Kind != hvaccess.KindConsole || o.p.VMID != e.vm || o.p.Address != "" || o.p.Port != 0 {
		t.Errorf("job parameters: %s", j.params)
	}
	if !strings.HasPrefix(o.p.StreamURL, "/api/agent/v1/hyperv/relay/"+o.res.SessionID.String()) || o.res.StreamPath != StreamPath(o.res.SessionID) {
		t.Errorf("paths: %+v %+v", o.p, o.res)
	}
	if o.res.HardEndsAt.Before(time.Now().Add(7*time.Hour)) || o.res.IdleMinutes != 30 || len(o.res.TakesOver) != 0 {
		t.Errorf("result: %+v", o.res)
	}
	br, ag := e.connect(e.admin, o)
	// guacd got the credentials and the console's security layer and pre-connection string.
	c := recvWithin(t, e.guacd.conns, "guacd's RDP connection")
	_ = c
	cn := e.guacd.lastConnect()
	if cn["security"] != "vmconnect" || cn["preconnection-blob"] != e.vm || cn["password"] != "hunter2-console-pw" || cn["username"] != "hvadmin" ||
		cn["width"] != "1280" || cn["enable-drive"] != "false" || cn["disable-copy"] != "true" || cn["disable-paste"] != "true" || cn["hostname"] != "127.0.0.1" {
		t.Errorf("connect: %v", cn)
	}
	// The password in memory is zeroed once the handshake used it.
	deadline := time.Now().Add(2 * time.Second)
	l := e.svc.get(o.res.SessionID)
	for l.takeCreds() != nil && time.Now().Before(deadline) { // the lock orders the read of pw after the zeroing
		time.Sleep(20 * time.Millisecond)
	}
	if !allZero(pw) {
		t.Errorf("the password was not zeroed: %q", pw)
	}
	// guacd's RDP bytes go to the agent; the agent's go to guacd and on to the viewer.
	if f := ag.next(t); f.typ != websocket.MessageBinary || string(f.data) != "RDP-HELLO" {
		t.Errorf("agent got %v %q", f.typ, f.data)
	}
	ag.binary(t, []byte("TARGET-BYTES"))
	br.waitFrame(t, "TARGET-BYTES")
	// The viewer's allowed instructions reach guacd.
	br.send(t, guacproto.Encode("key", "65293", "1"))
	if in := recvWithin(t, e.guacd.instructions, "a key"); in.Opcode != "key" || in.Args[0] != "65293" {
		t.Errorf("guacd got %v", in)
	}
	// The tunnel's ping is answered by the server and never reaches guacd.
	br.send(t, guacproto.Encode("", "ping", "123"))
	br.waitFrame(t, "4.ping,3.123")
	noneWithin(t, e.guacd.instructions, 200*time.Millisecond, "an instruction")
	// The row is open and the list shows it.
	if st, _ := e.sessionRow(o.res.SessionID); st != "open" {
		t.Errorf("state %s", st)
	}
	items, err := e.svc.List(e.ctx, e.admin.caller, e.host, 10)
	if err != nil || len(items) != 1 || items[0].State != "open" || !items[0].Mine || items[0].Operator != "admin@example.com" {
		t.Fatalf("list: %v %v", items, err)
	}
	// An open session shows when it reaches its longest time (the default is 8 hours from its start).
	if items[0].EndsAt == nil || items[0].EndsAt.Sub(items[0].CreatedAt) != 8*time.Hour {
		t.Errorf("endsAt %v for a session created at %v", items[0].EndsAt, items[0].CreatedAt)
	}
	// The viewer leaves.
	_ = br.ws.Close(websocket.StatusNormalClosure, "bye")
	if r := e.waitClosed(o.res.SessionID); r != hvaccess.CloseBrowserClosed {
		t.Errorf("reason %s", r)
	}
	ag.closed(t)
	if e.auditCount(hvaccess.AuditConsoleOpen) != 1 || e.auditCount(hvaccess.AuditConsoleClose) != 1 {
		t.Error("one open and one close record")
	}
	var bytesIn, bytesOut *int64
	_ = e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT bytes_in, bytes_out FROM hyperv_relay_sessions WHERE id = $1`, o.res.SessionID).Scan(&bytesIn, &bytesOut)
	})
	if bytesIn == nil || *bytesIn != int64(len("TARGET-BYTES")) || bytesOut == nil || *bytesOut < int64(len("RDP-HELLO")) {
		t.Errorf("byte counts %v %v", bytesIn, bytesOut)
	}
}

func allZero(b []byte) bool {
	for _, x := range b {
		if x != 0 {
			return false
		}
	}
	return true
}

// What the viewer may send is the contract's list; anything else closes the session.
func TestBrowserAllowList(t *testing.T) {
	e := newEnv(t)
	for _, tc := range []struct {
		name string
		msg  []byte
		kind string
		clip bool
	}{
		{"connect", guacproto.Encode("connect", "x"), hvaccess.KindConsole, false},
		{"file", guacproto.Encode("file", "1", "a", "b"), hvaccess.KindConsole, false},
		{"clipboard on a console", guacproto.Encode("clipboard", "1", "text/plain"), hvaccess.KindConsole, false},
		{"clipboard when the organization forbids it", guacproto.Encode("clipboard", "1", "text/plain"), hvaccess.KindGuestRDP, false},
		{"garbage", []byte("not guacamole"), hvaccess.KindConsole, false},
		{"a partial instruction", []byte("3.key,5.65"), hvaccess.KindConsole, false},
		{"an unknown tunnel message", guacproto.Encode("", "other"), hvaccess.KindConsole, false},
		{"bad arguments", guacproto.Encode("key", "x", "1"), hvaccess.KindConsole, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			in := e.consoleIn(e.vm, e.admin)
			if tc.kind == hvaccess.KindGuestRDP {
				in = e.guestIn(e.vm, e.admin, "10.77.0.11")
			}
			o := e.open(e.admin, in)
			br, _ := e.connect(e.admin, o)
			br.send(t, tc.msg)
			code, reason := br.closeCode(t)
			if code != 4015 || reason != hvaccess.CloseProtocolViolation {
				t.Errorf("closed with %d %q", code, reason)
			}
			if r := e.waitClosed(o.res.SessionID); r != hvaccess.CloseProtocolViolation {
				t.Errorf("row reason %s", r)
			}
			noneWithin(t, e.guacd.instructions, 100*time.Millisecond, "an instruction")
		})
	}
	t.Run("binary message", func(t *testing.T) {
		o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
		br, _ := e.connect(e.admin, o)
		_ = br.ws.Write(br.ctx, websocket.MessageBinary, []byte("x"))
		if code, _ := br.closeCode(t); code != 4015 {
			t.Errorf("code %d", code)
		}
	})
}

// The guest RDP clipboard is off by default, an organization setting, and a console never has one.
func TestGuestClipboardSetting(t *testing.T) {
	e := newEnv(t)
	if on, _ := e.svc.GuestClipboard(e.ctx, e.org); on {
		t.Fatal("the clipboard is off by default")
	}
	if err := e.svc.SetGuestClipboard(e.ctx, e.admin.caller, e.org, true); err != nil {
		t.Fatal(err)
	}
	o := e.open(e.admin, e.guestIn(e.vm, e.admin, "10.77.0.11"))
	br, _ := e.connect(e.admin, o)
	recvWithin(t, e.guacd.conns, "RDP")
	cn := e.guacd.lastConnect()
	if cn["disable-copy"] != "false" || cn["disable-paste"] != "false" || cn["security"] != "any" || cn["preconnection-blob"] != "" {
		t.Errorf("connect %v", cn)
	}
	br.send(t, append(guacproto.Encode("clipboard", "1", "text/plain"), guacproto.Encode("blob", "1", "aGk=")...))
	br.send(t, guacproto.Encode("end", "1"))
	for _, want := range []string{"clipboard", "blob", "end"} {
		if in := recvWithin(t, e.guacd.instructions, want); in.Opcode != want {
			t.Errorf("guacd got %v, want %s", in, want)
		}
	}
	// A console of the same organization still has none.
	o2 := e.open(e.admin, e.consoleIn(e.vm2, e.admin))
	br2, _ := e.connect(e.admin, o2)
	recvWithin(t, e.guacd.conns, "RDP")
	if e.guacd.lastConnect()["disable-copy"] != "true" {
		t.Error("a console never has the clipboard")
	}
	br2.send(t, guacproto.Encode("clipboard", "1", "text/plain"))
	if code, _ := br2.closeCode(t); code != 4015 {
		t.Errorf("code %d", code)
	}
}

// guacd's errors become the contract's codes, before and after the session opens.
func TestGuacdErrorsAreMapped(t *testing.T) {
	e := newEnv(t)
	for _, tc := range []struct {
		name, kind, msg, status, want string
		after                         bool
	}{
		{"console wrong password", hvaccess.KindConsole, "Authentication failure", "769", "host_auth_failed", false},
		{"console not an administrator", hvaccess.KindConsole, "Forcibly disconnected", "523", "host_auth_failed", false},
		{"console not running", hvaccess.KindConsole, "Security negotiation failed", "769", "vm_not_running", false},
		{"console no path", hvaccess.KindConsole, "Connection failed", "519", "no_host_path", false},
		{"guest wrong password", hvaccess.KindGuestRDP, "Authentication failure", "769", "guest_auth_failed", false},
		{"guest not rdp", hvaccess.KindGuestRDP, "Security negotiation failed", "769", "not_rdp", false},
		{"guest connection", hvaccess.KindGuestRDP, "Connection failed", "519", "not_rdp", false},
		{"other", hvaccess.KindConsole, "Something else", "512", "agent_stream_closed", false},
		{"after open", hvaccess.KindConsole, "Authentication failure", "769", "host_auth_failed", true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			e.guacd.failMsg, e.guacd.failStatus, e.guacd.errorAfterMsg, e.guacd.errorAfterStatus = "", "", "", ""
			if tc.after {
				e.guacd.errorAfterMsg, e.guacd.errorAfterStatus = tc.msg, tc.status
			} else {
				e.guacd.failMsg, e.guacd.failStatus = tc.msg, tc.status
			}
			in := e.consoleIn(e.vm, e.admin)
			if tc.kind == hvaccess.KindGuestRDP {
				in = e.guestIn(e.vm, e.admin, "10.77.0.11")
			}
			o := e.open(e.admin, in)
			br, _ := e.connect(e.admin, o)
			if r := e.waitClosed(o.res.SessionID); r != tc.want {
				t.Errorf("reason %s, want %s", r, tc.want)
			}
			_, reason := br.closeCode(t)
			if reason != tc.want {
				t.Errorf("the viewer was told %q", reason)
			}
		})
	}
}

// A refusal the agent sends on its stream, or a close reason, is the row's reason.
func TestAgentClosesAreRecorded(t *testing.T) {
	e := newEnv(t)
	for _, tc := range []struct{ send, want string }{
		{"target_changed", "target_changed"}, {"pcb_mismatch", "pcb_mismatch"}, {"not_rdp", "not_rdp"},
		{"vm_stopped", "vm_stopped"}, {"no_host_path", "no_host_path"}, {"gibberish", "agent_stream_closed"}, {"", "agent_stream_closed"},
	} {
		t.Run(tc.send, func(t *testing.T) {
			o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
			br, ag := e.connect(e.admin, o)
			recvWithin(t, e.guacd.conns, "RDP")
			ag.control(t, hvaccess.ControlFrame{T: hvaccess.ControlClose, Reason: tc.send})
			if r := e.waitClosed(o.res.SessionID); r != tc.want {
				t.Errorf("reason %s", r)
			}
			code, _ := br.closeCode(t)
			if want := int(wsCode(tc.want)); int(code) != want {
				t.Errorf("code %d, want %d", code, want)
			}
		})
	}
	t.Run("the agent hangs up", func(t *testing.T) {
		o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
		_, ag := e.connect(e.admin, o)
		_ = ag.ws.Close(websocket.StatusNormalClosure, "")
		if r := e.waitClosed(o.res.SessionID); r != hvaccess.CloseAgentStreamClosed {
			t.Errorf("reason %s", r)
		}
	})
	t.Run("bad control frames", func(t *testing.T) {
		for _, bad := range []string{"not json", `{"t":"explode"}`} {
			o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
			ag, _, err := e.dialAgent(o.res.SessionID, o.token, true)
			if err != nil {
				t.Fatal(err)
			}
			_ = ag.ws.Write(ag.ctx, websocket.MessageText, []byte(bad))
			if r := e.waitClosed(o.res.SessionID); r != hvaccess.CloseProtocolViolation {
				t.Errorf("%q: reason %s", bad, r)
			}
		}
	})
}

// The server pings the agent and ends a session whose agent stops answering.
func TestAgentPing(t *testing.T) {
	oldP, oldL := pingInterval.Get(), lostAfter.Get()
	pingInterval.Set(150 * time.Millisecond)
	lostAfter.Set(400 * time.Millisecond)
	t.Cleanup(func() { pingInterval.Set(oldP); lostAfter.Set(oldL) })
	e := newEnv(t)
	o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
	_, ag := e.connect(e.admin, o)
	recvWithin(t, e.guacd.conns, "RDP")
	if f := ag.next(t); string(f.data) != "RDP-HELLO" {
		t.Fatal(string(f.data))
	}
	// An agent that answers keeps the session.
	for i := 0; i < 3; i++ {
		f := ag.next(t)
		if f.typ != websocket.MessageText || !strings.Contains(string(f.data), `"ping"`) {
			t.Fatalf("frame %q", f.data)
		}
		ag.control(t, hvaccess.ControlFrame{T: hvaccess.ControlPong})
	}
	if st, _ := e.sessionRow(o.res.SessionID); st != "open" {
		t.Fatalf("state %s", st)
	}
	// One that stays silent loses it.
	if r := e.waitClosed(o.res.SessionID); r != hvaccess.CloseAgentLost {
		t.Errorf("reason %s", r)
	}
	var ping *time.Time
	_ = e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT last_ping_at FROM hyperv_relay_sessions WHERE id = $1`, o.res.SessionID).Scan(&ping)
	})
	if ping == nil {
		t.Error("the answer was recorded")
	}
}

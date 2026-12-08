//go:build integration

// The temporary console account (ADR-0104 amendment): a console opened with no typed account. The host's agent makes the account and
// sends its name and password in one stream frame; the server holds them in memory for guacd's handshake and keeps them nowhere.
//
//nolint:bodyclose
package relay

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

const (
	tmpUser = "EasyRMM-C-0a1b2c3d"
	// tmpPass is a made-up password of the shape the agent makes. It is searched for everywhere it must not be.
	tmpPass = "Zq9!kD3#vB7$xW2&mN5*pL8@tR4^yH6+sJ1_cF0-"
)

// tempIn is a console request for a temporary account: no account typed, saved or sent.
func (e *env) tempIn(vm string, p *person) OpenInput {
	return OpenInput{Host: e.host, VMID: vm, WebSession: p.web, Kind: hvaccess.KindConsole, Credential: CredentialInput{Temporary: true}, Size: Size{Width: 1280, Height: 720}}
}

// account sends the agent's account frame. The frame is written by hand: a Secret marshals as "***".
func (a *fakeAgent) account(t *testing.T, user, pw string) {
	t.Helper()
	b, _ := json.Marshal(map[string]string{"t": hvaccess.ControlAccount, "user": user, "password": pw})
	if err := a.ws.Write(a.ctx, websocket.MessageText, b); err != nil {
		t.Fatal(err)
	}
}

// everywhere is every place the server could have put the password: its log, the audit log, the session rows, the saved
// credentials the fake holds, the job parameters, and the API's own view of the sessions.
func (e *env) everywhere(t *testing.T, host uuid.UUID) string {
	t.Helper()
	var sb strings.Builder
	sb.WriteString(e.logs.String())
	_ = e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		for _, q := range []string{`SELECT coalesce(string_agg(details::text, ' '), '') FROM audit_log`, `SELECT coalesce(string_agg(t::text, ' '), '') FROM hyperv_relay_sessions t`, `SELECT coalesce(string_agg(t::text, ' '), '') FROM remote_grants t`} {
			var s string
			if err := tx.QueryRow(e.ctx, q).Scan(&s); err != nil {
				t.Fatal(err)
			}
			sb.WriteString(s)
		}
		return nil
	})
	e.jobs.mu.Lock()
	for _, j := range e.jobs.starts {
		sb.Write(j.params)
	}
	e.jobs.mu.Unlock()
	items, err := e.svc.List(e.ctx, e.admin.caller, host, 50)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := json.Marshal(items)
	sb.Write(b)
	return sb.String()
}

func (e *env) auditDetails(action string) []map[string]any {
	e.t.Helper()
	var out []map[string]any
	if err := e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(e.ctx, `SELECT details FROM audit_log WHERE action = $1 ORDER BY occurred_at`, action)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var raw []byte
			if err := rows.Scan(&raw); err != nil {
				return err
			}
			var m map[string]any
			_ = json.Unmarshal(raw, &m)
			out = append(out, m)
		}
		return rows.Err()
	}); err != nil {
		e.t.Fatal(err)
	}
	return out
}

// One click: no form, no credential in the request. The job asks the agent for a temporary account valid for the session's hard
// maximum; the agent's account frame reaches guacd as the username and password; the password is in nothing the server keeps.
func TestTemporaryAccountConsoleEndToEnd(t *testing.T) {
	e := newEnv(t)
	o := e.open(e.admin, e.tempIn(e.vm, e.admin))
	if !o.p.TempAccount || o.p.HardSeconds != 8*3600 || o.p.Kind != hvaccess.KindConsole || o.p.Address != "" {
		t.Fatalf("job parameters: %+v", o.p)
	}
	if got := e.creds.all(); len(got) != 0 {
		t.Fatalf("a saved credential was opened: %v", got)
	}
	if st, _ := e.sessionRow(o.res.SessionID); st != "pending" {
		t.Fatalf("state %s", st)
	}
	var mode string
	_ = e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT credential_mode FROM hyperv_relay_sessions WHERE id = $1`, o.res.SessionID).Scan(&mode)
	})
	if mode != hvaccess.CredentialModeTemporary {
		t.Fatalf("credential_mode %q", mode)
	}
	// The agent: dial, the account frame, ready. Then the viewer.
	ag, resp, err := e.dialAgent(o.res.SessionID, o.token, true)
	closeBody(resp)
	if err != nil {
		t.Fatal(err)
	}
	ag.account(t, tmpUser, tmpPass)
	ag.control(t, hvaccess.ControlFrame{T: hvaccess.ControlReady})
	e.as(e.admin)
	br, resp, err := e.dialBrowser(o.res.SessionID, o.res.Ticket, e.srv.URL)
	closeBody(resp)
	if err != nil {
		t.Fatal(err)
	}
	br.next(t)
	recvWithin(t, e.guacd.conns, "guacd's RDP connection")
	cn := e.guacd.lastConnect()
	if cn["username"] != tmpUser || cn["password"] != tmpPass || cn["domain"] != "" || cn["security"] != "vmconnect" || cn["preconnection-blob"] != e.vm {
		t.Errorf("connect: %v", cn)
	}
	// The row turns open just after guacd's handshake: wait for it.
	st := ""
	for i := 0; i < 100 && st != "open"; i++ {
		if st, _ = e.sessionRow(o.res.SessionID); st != "open" {
			time.Sleep(50 * time.Millisecond)
		}
	}
	if st != "open" {
		t.Errorf("state %s", st)
	}
	// Nothing the server keeps has the password, while the session is open and after it ends.
	if all := e.everywhere(t, e.host); strings.Contains(all, tmpPass) || strings.Contains(all, tmpPass[:12]) {
		t.Fatalf("the password is in what the server keeps while the session is open")
	}
	_ = br.ws.Close(websocket.StatusNormalClosure, "bye")
	if r := e.waitClosed(o.res.SessionID); r != hvaccess.CloseBrowserClosed {
		t.Errorf("reason %s", r)
	}
	// The agent is told to end its relay, which removes the account and its grant.
	ag.closed(t)
	if all := e.everywhere(t, e.host); strings.Contains(all, tmpPass) || strings.Contains(all, tmpPass[:12]) {
		t.Fatal("the password is in what the server keeps after the session ended")
	}
	// The audit rows name the account that was made, how the session was opened, and no password.
	open, closed := e.auditDetails(hvaccess.AuditConsoleOpen), e.auditDetails(hvaccess.AuditConsoleClose)
	if len(open) != 1 || len(closed) != 1 || open[0]["credentialMode"] != hvaccess.CredentialModeTemporary || closed[0]["temporaryAccount"] != tmpUser {
		t.Errorf("audit: %v %v", open, closed)
	}
	// The held copy of the password is gone.
	l := e.svc.get(o.res.SessionID)
	if l != nil && l.takeCreds() != nil {
		t.Error("the credentials are still held")
	}
}

// The account frame is accepted once, before ready, for a session opened for it, with a name and password of the shapes the agent
// makes. Anything else ends the session as a protocol violation, and the password is kept nowhere.
func TestAccountFrameAbuseEndsTheSession(t *testing.T) {
	e := newEnv(t)
	cases := []struct {
		name string
		temp bool
		send func(t *testing.T, a *fakeAgent)
	}{
		{"a session that did not ask for one", false, func(t *testing.T, a *fakeAgent) { a.account(t, tmpUser, tmpPass) }},
		{"a name of another shape", true, func(t *testing.T, a *fakeAgent) { a.account(t, "Administrator", tmpPass) }},
		{"a name with a domain", true, func(t *testing.T, a *fakeAgent) { a.account(t, `HV-1\`+tmpUser, tmpPass) }},
		{"a short password", true, func(t *testing.T, a *fakeAgent) { a.account(t, tmpUser, "Short1!") }},
		{"a very long password", true, func(t *testing.T, a *fakeAgent) { a.account(t, tmpUser, strings.Repeat("aB1!", 40)) }},
		{"a password with a NUL", true, func(t *testing.T, a *fakeAgent) { a.account(t, tmpUser, tmpPass[:20]+"\x00"+tmpPass[21:]) }},
		{"two frames", true, func(t *testing.T, a *fakeAgent) { a.account(t, tmpUser, tmpPass); a.account(t, tmpUser, tmpPass) }},
		{"after ready", true, func(t *testing.T, a *fakeAgent) {
			a.control(t, hvaccess.ControlFrame{T: hvaccess.ControlReady})
			time.Sleep(100 * time.Millisecond)
			a.account(t, tmpUser, tmpPass)
		}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			in := e.consoleIn(e.vm, e.admin)
			if c.temp {
				in = e.tempIn(e.vm, e.admin)
			}
			o := e.open(e.admin, in)
			ag, resp, err := e.dialAgent(o.res.SessionID, o.token, true)
			closeBody(resp)
			if err != nil {
				t.Fatal(err)
			}
			c.send(t, ag)
			if r := e.waitClosed(o.res.SessionID); r != hvaccess.CloseProtocolViolation {
				t.Errorf("reason %s", r)
			}
			ag.closed(t)
			if all := e.everywhere(t, e.host); strings.Contains(all, tmpPass) {
				t.Error("the password was kept")
			}
		})
	}
}

// What the viewer is told when a temporary account cannot be made: the agent's refusal code, from its close frame or from the job's
// answer, ends the session with that code, and the contract has a sentence for each.
func TestTemporaryAccountRefusalsReachTheViewer(t *testing.T) {
	e := newEnv(t)
	for _, code := range []string{"account_dc", "account_denied_network", "account_no_grant", "account_refused"} {
		if hvaccess.Refusals[code] == "" {
			t.Fatalf("no sentence for %s", code)
		}
		t.Run("from the job: "+code, func(t *testing.T) {
			o := e.open(e.admin, e.tempIn(e.vm, e.admin))
			e.svc.RelayOpenResult(e.ctx, o.res.SessionID, false, code)
			if r := e.waitClosed(o.res.SessionID); r != code {
				t.Errorf("reason %s", r)
			}
			// The viewer's stream request is answered with the code, so the dialog can say why.
			err := e.svc.closedAnswer(e.ctx, e.admin.caller, e.admin.web, o.res.SessionID)
			if ae, ok := apperr.As(err); !ok || ae.Code != code {
				t.Errorf("answer %v", err)
			}
		})
		t.Run("from the agent's close: "+code, func(t *testing.T) {
			o := e.open(e.admin, e.tempIn(e.vm, e.admin))
			ag, resp, err := e.dialAgent(o.res.SessionID, o.token, true)
			closeBody(resp)
			if err != nil {
				t.Fatal(err)
			}
			ag.control(t, hvaccess.ControlFrame{T: hvaccess.ControlClose, Reason: code})
			if r := e.waitClosed(o.res.SessionID); r != code {
				t.Errorf("reason %s", r)
			}
		})
	}
}

// A request for a temporary account is refused at once, with the code the dialog turns into its typed form, when the agent
// cannot make one; it is for a console only and never with an account sent too.
func TestTemporaryAccountRequestChecks(t *testing.T) {
	e := newEnv(t)
	e.exec(`UPDATE devices SET agent_accepts = ARRAY[$2]::text[] WHERE id = $1`, e.host, hvaccess.CapabilityRelay)
	_, err := e.svc.Open(e.ctx, e.admin.caller, e.tempIn(e.vm, e.admin))
	if ae, ok := apperr.As(err); !ok || ae.Code != "agent_too_old" {
		t.Fatalf("an agent that cannot make accounts: %v", err)
	}
	if _, ok := e.jobs.last(hvaccess.ActionRelayOpen); ok {
		t.Fatal("a job was started")
	}
	if e.auditCount(hvaccess.AuditConsoleDenied) != 1 {
		t.Errorf("the refusal is audited: %d", e.auditCount(hvaccess.AuditConsoleDenied))
	}
	e.exec(`UPDATE devices SET agent_accepts = ARRAY[$2, $3]::text[] WHERE id = $1`, e.host, hvaccess.CapabilityRelay, hvaccess.CapabilityConsoleAccount)
	bad := map[string]func() OpenInput{
		"a guest remote desktop": func() OpenInput {
			in := e.guestIn(e.vm, e.admin, "10.77.0.11")
			in.Credential = CredentialInput{Temporary: true}
			return in
		},
		"with a typed account too": func() OpenInput { in := e.tempIn(e.vm, e.admin); in.Credential.Username = "u"; return in },
		"with a password too": func() OpenInput {
			in := e.tempIn(e.vm, e.admin)
			in.Credential.Password = hvaccess.Secret("pw")
			return in
		},
	}
	for name, mk := range bad {
		in := mk()
		pw := in.Credential.Password
		if _, err := e.svc.Open(e.ctx, e.admin.caller, in); err == nil || !isStatus(err, apperr.KindInvalid, "") {
			t.Errorf("%s: %v", name, err)
		}
		if !allZero(pw) {
			t.Errorf("%s: the password was not zeroed", name)
		}
	}
	// A technician has no console right: a temporary account is no way round it.
	if _, err := e.svc.Open(e.ctx, e.tech.caller, e.tempIn(e.vm, e.tech)); err == nil || !isStatus(err, apperr.KindForbidden, "") {
		t.Errorf("a technician: %v", err)
	}
	// A VM that is off is refused as before.
	if _, err := e.svc.Open(e.ctx, e.admin.caller, e.tempIn(e.vmOff, e.admin)); err == nil {
		t.Error("a VM that is off was opened")
	}
}

// Every way a temporary-account session can end tells the agent, whose relay then removes the account and its grant, and
// leaves the password nowhere: the operator, a host that moves, the server stopping, and the viewer's window closing.
func TestEveryEndOfATemporaryAccountSessionTellsTheAgent(t *testing.T) {
	e := newEnv(t)
	setup := func(t *testing.T) (*openedSession, *fakeAgent) {
		o := e.open(e.admin, e.tempIn(e.vm, e.admin))
		ag, resp, err := e.dialAgent(o.res.SessionID, o.token, true)
		closeBody(resp)
		if err != nil {
			t.Fatal(err)
		}
		ag.account(t, tmpUser, tmpPass)
		ag.control(t, hvaccess.ControlFrame{T: hvaccess.ControlReady})
		// The dial returns when the handshake is done, before the server has registered the stream on the session; an end in that gap
		// has no stream to tell. The server has the stream once it has handled the ready frame.
		select {
		case <-e.svc.get(o.res.SessionID).agentReady:
		case <-time.After(5 * time.Second):
			t.Fatal("the server did not handle the agent's ready frame")
		}
		return o, ag
	}
	sawClose := func(t *testing.T, ag *fakeAgent, want string) {
		t.Helper()
		deadline := time.After(5 * time.Second)
		for {
			select {
			case f, ok := <-ag.frames:
				if !ok {
					t.Fatal("the stream closed without a close frame")
				}
				var c hvaccess.ControlFrame
				if f.typ == websocket.MessageText && json.Unmarshal(f.data, &c) == nil && c.T == hvaccess.ControlClose {
					if c.Reason != want {
						t.Fatalf("close reason %q, want %q", c.Reason, want)
					}
					return
				}
			case <-deadline:
				t.Fatal("the agent was not told")
			}
		}
	}
	t.Run("the operator ends it", func(t *testing.T) {
		o, ag := setup(t)
		if err := e.svc.End(e.ctx, e.admin.caller, e.host, o.res.SessionID); err != nil {
			t.Fatal(err)
		}
		sawClose(t, ag, hvaccess.CloseOperatorEnded)
	})
	t.Run("the host moves to another organization", func(t *testing.T) {
		o, ag := setup(t)
		e.svc.EndForDevices(e.ctx, []uuid.UUID{e.host})
		sawClose(t, ag, hvaccess.CloseDeviceMoved)
		if r := e.waitClosed(o.res.SessionID); r != hvaccess.CloseDeviceMoved {
			t.Errorf("reason %s", r)
		}
	})
	t.Run("a second console from the same window replaces it", func(t *testing.T) {
		_, ag := setup(t)
		in := e.tempIn(e.vm, e.admin)
		e.open(e.admin, in)
		sawClose(t, ag, hvaccess.CloseReplaced)
	})
	t.Run("the server stops", func(t *testing.T) {
		_, ag := setup(t)
		e.svc.mu.Lock()
		e.svc.stopping = true
		var ls []*live
		for _, l := range e.svc.live {
			ls = append(ls, l)
		}
		e.svc.mu.Unlock()
		for _, l := range ls {
			e.svc.end(l, hvaccess.CloseServerStopping)
		}
		sawClose(t, ag, hvaccess.CloseServerStopping)
	})
	if all := e.everywhere(t, e.host); strings.Contains(all, tmpPass) {
		t.Fatal("the password is in what the server keeps")
	}
}

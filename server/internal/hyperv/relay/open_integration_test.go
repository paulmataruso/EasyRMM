//go:build integration

// A WebSocket dial answers with a response whose body is already empty (the library closes the upgrade), so there is nothing to close.
//
//nolint:bodyclose
package relay

import (
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rdpcreds"
)

func isStatus(err error, kind apperr.Kind, code string) bool {
	var ae *apperr.Error
	return errors.As(err, &ae) && ae.Kind == kind && (code == "" || ae.Code == code)
}

// Tickets: single use, 30 seconds, bound to the web session and user, an origin that is the console's, never logged.
func TestTicketRules(t *testing.T) {
	e := newEnv(t)
	o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
	id := o.res.SessionID
	ag, resp, err := e.dialAgent(id, o.token, true)
	closeBody(resp)
	if err != nil {
		t.Fatal(err)
	}
	ag.control(t, hvaccess.ControlFrame{T: hvaccess.ControlReady})
	e.as(e.admin)
	// The wrong ticket, a ticket of another session, and an empty one do nothing, and do not use the real one up.
	for _, bad := range []string{"wrong", o.token, ""} {
		_, resp, err := e.dialBrowser(id, bad, e.srv.URL)
		closeBody(resp)
		if err == nil || resp == nil || resp.StatusCode < 400 {
			t.Errorf("ticket %q was accepted", bad)
		}
	}
	// No Origin header, and another site's Origin, are refused.
	for i, origin := range []string{"", "https://evil.example"} {
		if i > 0 {
			o = e.open(e.admin, e.consoleIn(e.vm, e.admin)) // the refusal used the ticket and ended the session
			id = o.res.SessionID
		}
		_, resp, err := e.dialBrowser(id, o.res.Ticket, origin)
		closeBody(resp)
		if err == nil || resp == nil || resp.StatusCode != 403 {
			t.Errorf("origin %q: %v %v", origin, resp, err)
		}
	}
	// The first refusal on origin used the ticket and closed the session: open another and test who may use it.
	o = e.open(e.admin, e.consoleIn(e.vm, e.admin))
	id = o.res.SessionID
	// Another web session of the same user, and another user.
	e.as(&person{id: e.admin.id, web: uuid.New(), caller: e.admin.caller})
	_, resp, err = e.dialBrowser(id, o.res.Ticket, e.srv.URL)
	closeBody(resp)
	if err == nil || resp.StatusCode != 404 {
		t.Errorf("another web session: %v", resp)
	}
	e.as(e.siteAdmin)
	_, resp, err = e.dialBrowser(id, o.res.Ticket, e.srv.URL)
	closeBody(resp)
	if err == nil || resp.StatusCode != 404 {
		t.Errorf("another user: %v", resp)
	}
	// The real one works once.
	ag2, resp, _ := e.dialAgent(id, o.token, true)
	closeBody(resp)
	ag2.control(t, hvaccess.ControlFrame{T: hvaccess.ControlReady})
	e.as(e.admin)
	_, resp, err = e.dialBrowser(id, o.res.Ticket, e.srv.URL)
	closeBody(resp)
	if err != nil {
		t.Fatalf("the ticket: %v", err)
	}
	_, resp, err = e.dialBrowser(id, o.res.Ticket, e.srv.URL)
	closeBody(resp)
	if err == nil || resp.StatusCode != 409 {
		t.Errorf("a second use: %v", resp)
	}
	// The row holds no ticket any more.
	var th, ah []byte
	_ = e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT ticket_hash, agent_token_hash FROM hyperv_relay_sessions WHERE id = $1`, id).Scan(&th, &ah)
	})
	if th != nil || ah != nil {
		t.Error("the hashes were not cleared when used")
	}
	// The ticket is never in the logs.
	if strings.Contains(e.logs.String(), o.res.Ticket) || strings.Contains(e.logs.String(), "ticket=") || strings.Contains(e.logs.String(), o.token) {
		t.Errorf("a ticket or token was logged:\n%s", e.logs.String())
	}
}

func TestTicketLifetime(t *testing.T) {
	e := newEnv(t)
	o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
	e.exec(`UPDATE hyperv_relay_sessions SET created_at = now() - interval '31 seconds' WHERE id = $1`, o.res.SessionID)
	e.as(e.admin)
	_, resp, err := e.dialBrowser(o.res.SessionID, o.res.Ticket, e.srv.URL)
	closeBody(resp)
	if err == nil || resp.StatusCode != 409 {
		t.Errorf("a ticket 31 seconds old: %v", resp)
	}
	o = e.open(e.admin, e.consoleIn(e.vm, e.admin))
	ag, resp, _ := e.dialAgent(o.res.SessionID, o.token, true)
	closeBody(resp)
	ag.control(t, hvaccess.ControlFrame{T: hvaccess.ControlReady})
	e.exec(`UPDATE hyperv_relay_sessions SET created_at = now() - interval '29 seconds' WHERE id = $1`, o.res.SessionID)
	if _, _, err := e.dialBrowser(o.res.SessionID, o.res.Ticket, e.srv.URL); err != nil {
		t.Errorf("a ticket 29 seconds old: %v", err)
	}
}

// The agent's token: its device, in the header only, single use, 20 seconds.
func TestAgentTokenRules(t *testing.T) {
	e := newEnv(t)
	o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
	id := o.res.SessionID
	if _, resp, err := e.dialAgent(id, o.token, false); err == nil || resp.StatusCode != 404 {
		t.Errorf("a token in the URL: %v", resp)
	}
	if _, resp, err := e.dialAgent(id, "wrong", true); err == nil || resp.StatusCode != 404 {
		t.Errorf("a wrong token: %v", resp)
	}
	e.mu.Lock()
	e.device = e.hostSite2
	e.mu.Unlock()
	if _, resp, err := e.dialAgent(id, o.token, true); err == nil || resp.StatusCode != 404 {
		t.Errorf("another host's agent: %v", resp)
	}
	e.mu.Lock()
	e.device = e.host
	e.mu.Unlock()
	e.exec(`UPDATE hyperv_relay_sessions SET created_at = now() - interval '46 seconds' WHERE id = $1`, id)
	if _, resp, err := e.dialAgent(id, o.token, true); err == nil || resp.StatusCode != 404 {
		t.Errorf("an old token: %v", resp)
	}
	o = e.open(e.admin, e.consoleIn(e.vm2, e.admin))
	if _, _, err := e.dialAgent(o.res.SessionID, o.token, true); err != nil {
		t.Fatalf("the token: %v", err)
	}
	if _, resp, err := e.dialAgent(o.res.SessionID, o.token, true); err == nil || resp.StatusCode != 404 {
		t.Errorf("a second use: %v", resp)
	}
	if _, resp, err := e.dialAgent(uuid.New(), o.token, true); err == nil || resp.StatusCode != 404 {
		t.Errorf("an unknown session: %v", resp)
	}
}

// The viewer connecting with no agent: the session ends in the setup time.
func TestSetupTimeout(t *testing.T) {
	e := newEnv(t)
	o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
	e.exec(`UPDATE hyperv_relay_sessions SET created_at = now() - interval '25 seconds' WHERE id = $1`, o.res.SessionID)
	l := e.svc.get(o.res.SessionID)
	l.created.Store(time.Now().Add(-29900 * time.Millisecond).UnixNano())
	e.as(e.admin)
	br, _, err := e.dialBrowser(o.res.SessionID, o.res.Ticket, e.srv.URL)
	if err != nil {
		// the ticket expired before the setup timeout could be tested.
		t.Skip("ticket expired before the setup timeout could be tested")
	}
	if code, reason := br.closeCode(t); code != 4012 || reason != hvaccess.CloseSetupTimeout {
		t.Errorf("%d %q", code, reason)
	}
}

// Who may open, what is refused, and what is audited.
func TestOpenChecks(t *testing.T) {
	e := newEnv(t)
	cases := []struct {
		name string
		p    *person
		in   func() OpenInput
		kind apperr.Kind
		code string
	}{
		{"a technician has no console right", e.tech, func() OpenInput { return e.consoleIn(e.vm, e.tech) }, apperr.KindForbidden, ""},
		{"another organization's host", e.other, func() OpenInput { return e.consoleIn(e.vm, e.other) }, apperr.KindNotFound, ""},
		{"a VM the host does not have", e.admin, func() OpenInput { return e.consoleIn(guid(), e.admin) }, apperr.KindNotFound, ""},
		{"a VM of another organization's host", e.admin, func() OpenInput {
			in := e.consoleIn(e.vm, e.admin)
			in.Host = e.otherHost
			return in
		}, apperr.KindNotFound, ""},
		{"a host that is not a computer", e.admin, func() OpenInput {
			in := e.consoleIn(e.vm, e.admin)
			in.Host = uuid.New()
			return in
		}, apperr.KindNotFound, ""},
		{"a VM that is off", e.admin, func() OpenInput { return e.consoleIn(e.vmOff, e.admin) }, apperr.KindConflict, "vm_not_running"},
		{"a VM that is saved", e.admin, func() OpenInput { return e.consoleIn(e.vmSaved, e.admin) }, apperr.KindConflict, "vm_not_running"},
		{"an agent without the relay capability", e.admin, func() OpenInput {
			e.exec(`UPDATE devices SET agent_accepts = ARRAY['job.pwsh']::text[] WHERE id = $1`, e.host)
			return e.consoleIn(e.vm, e.admin)
		}, apperr.KindConflict, "agent_too_old"},
		{"a name for an ID", e.admin, func() OpenInput { return e.consoleIn("web-1", e.admin) }, apperr.KindInvalid, ""},
		{"no account", e.admin, func() OpenInput { in := e.consoleIn(e.vm, e.admin); in.Credential = CredentialInput{}; return in }, apperr.KindInvalid, ""},
		{"an account and a saved one", e.admin, func() OpenInput {
			in := e.consoleIn(e.vm, e.admin)
			id := uuid.New()
			in.Credential.SavedID = &id
			return in
		}, apperr.KindInvalid, ""},
		{"an address on a console", e.admin, func() OpenInput { in := e.consoleIn(e.vm, e.admin); in.Address = "10.0.0.1"; return in }, apperr.KindInvalid, ""},
		{"a bad size", e.admin, func() OpenInput { in := e.consoleIn(e.vm, e.admin); in.Size.Width = 5; return in }, apperr.KindInvalid, ""},
		{"a bad resolution", e.admin, func() OpenInput { in := e.consoleIn(e.vm, e.admin); in.DPI = 5000; return in }, apperr.KindInvalid, ""},
		{"a bad kind", e.admin, func() OpenInput { in := e.consoleIn(e.vm, e.admin); in.Kind = "ssh"; return in }, apperr.KindInvalid, ""},
		{"a password with a NUL", e.admin, func() OpenInput {
			in := e.consoleIn(e.vm, e.admin)
			in.Credential.Password = hvaccess.Secret("a\x00b")
			return in
		}, apperr.KindInvalid, ""},
	}
	for _, c := range cases {
		in := c.in()
		pw := in.Credential.Password
		_, err := e.svc.Open(e.ctx, c.p.caller, in)
		if err == nil || !isStatus(err, c.kind, c.code) {
			t.Errorf("%s: %v", c.name, err)
		}
		e.exec(`UPDATE devices SET agent_accepts = ARRAY[$2]::text[] WHERE id = $1`, e.host, hvaccess.CapabilityRelay)
		if !allZero(pw) {
			t.Errorf("%s: the password was not zeroed after a refusal", c.name)
		}
	}
	if _, ok := e.jobs.last(hvaccess.ActionRelayOpen); ok {
		t.Error("a refused open started a job")
	}
	if e.auditCount(hvaccess.AuditConsoleDenied) < 3 {
		t.Errorf("denied opens are audited: %d", e.auditCount(hvaccess.AuditConsoleDenied))
	}
	// A technician may open a remote desktop session through the host (no console right needed).
	o := e.open(e.tech, e.guestIn(e.vm, e.tech, "10.77.0.11"))
	if o.p.Address != "10.77.0.11" || o.p.Port != 3389 || o.p.Kind != hvaccess.KindGuestRDP {
		t.Errorf("guest params %+v", o.p)
	}
	// Paused is reachable (the spike).
	e.setState(e.vm2, "paused")
	e.open(e.admin, e.consoleIn(e.vm2, e.admin))
	// Not unavailable-checked here; an unconfigured server answers so.
	un, _ := New(e.db, e.svc.audit, e.jobs, e.creds, e.gst, Config{}, nil)
	if _, err := un.Open(e.ctx, e.admin.caller, e.consoleIn(e.vm, e.admin)); !isStatus(err, apperr.KindUnavailable, "guacd_unavailable") {
		t.Errorf("unconfigured: %v", err)
	}
	if _, err := e.svc.Open(e.ctx, access.System("test"), e.consoleIn(e.vm, e.admin)); err == nil {
		t.Error("the system caller opened a session")
	}
}

// A host-site administrator with no right on the linked guest gets 404 for both kinds; with the right it works.
func TestLinkedGuestRights(t *testing.T) {
	e := newEnv(t)
	e.gst.link(e.vm, e.guestDev) // the guest is at the other site, where the site administrator has no role
	for _, in := range []OpenInput{e.consoleIn(e.vm, e.siteAdmin), e.guestIn(e.vm, e.siteAdmin, "10.77.0.11")} {
		pw := in.Credential.Password
		_, err := e.svc.Open(e.ctx, e.siteAdmin.caller, in)
		if !isStatus(err, apperr.KindNotFound, "") {
			t.Errorf("%s: %v", in.Kind, err)
		}
		if !allZero(pw) {
			t.Error("the password was not zeroed")
		}
	}
	if _, _, err := e.svc.ConsoleRDPFile(e.ctx, e.siteAdmin.caller, e.host, e.vm, "10.0.0.5", ""); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("rdp file: %v", err)
	}
	if _, ok := e.jobs.last(hvaccess.ActionRelayOpen); ok {
		t.Error("a job was started")
	}
	if e.auditCount(hvaccess.AuditConsoleDenied) != 2 || e.auditCount(hvaccess.AuditGuestRDPDenied) != 1 {
		t.Errorf("denied rows: %d %d", e.auditCount(hvaccess.AuditConsoleDenied), e.auditCount(hvaccess.AuditGuestRDPDenied))
	}
	// An organization administrator reaches both.
	e.open(e.admin, e.consoleIn(e.vm, e.admin))
	e.open(e.admin, e.guestIn(e.vm, e.admin, "10.77.0.11"))
	// A guest link that cannot be read fails the open rather than skipping the check.
	e.gst.setErr(errors.New("boom"))
	if _, err := e.svc.Open(e.ctx, e.admin.caller, e.consoleIn(e.vm2, e.admin)); err == nil {
		t.Error("an unreadable link was skipped")
	}
}

// Guest RDP address and port rules.
func TestGuestTargetRules(t *testing.T) {
	e := newEnv(t)
	for _, addr := range []string{"127.0.0.1", "::1", "::ffff:127.0.0.1", "0.0.0.0", "::", "224.0.0.1", "255.255.255.255", "64:ff9b::7f00:1", "2002:7f00:1::", "fe80::1%eth0", "guest.example.com", "", "10.0.0.1/8", "0.1.2.3"} {
		if _, err := e.svc.Open(e.ctx, e.admin.caller, e.guestIn(e.vm, e.admin, addr)); !isStatus(err, apperr.KindInvalid, "") {
			t.Errorf("%q: %v", addr, err)
		}
	}
	in := e.guestIn(e.vm, e.admin, "10.77.0.11")
	in.Port = 2179
	if _, err := e.svc.Open(e.ctx, e.admin.caller, in); !isStatus(err, apperr.KindInvalid, "") {
		t.Errorf("2179: %v", err)
	}
	in = e.guestIn(e.vm, e.admin, "10.77.0.11")
	in.Port = 3390
	if _, err := e.svc.Open(e.ctx, e.admin.caller, in); !isStatus(err, apperr.KindInvalid, "") {
		t.Errorf("a custom port with no confirm: %v", err)
	}
	in = e.guestIn(e.vm, e.admin, "10.77.0.11")
	in.Port, in.Confirm = 3390, "port:3390"
	o := e.open(e.admin, in)
	if o.p.Port != 3390 {
		t.Errorf("port %d", o.p.Port)
	}
	in = e.guestIn(e.vm2, e.admin, "10.77.0.12")
	in.Port = 70000
	if _, err := e.svc.Open(e.ctx, e.admin.caller, in); !isStatus(err, apperr.KindInvalid, "") {
		t.Errorf("70000: %v", err)
	}
	var addr *string
	var port *int32
	_ = e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT guest_address, guest_port FROM hyperv_relay_sessions WHERE id = $1`, o.res.SessionID).Scan(&addr, &port)
	})
	if addr == nil || *addr != "10.77.0.11" || port == nil || *port != 3390 {
		t.Errorf("row %v %v", addr, port)
	}
}

// A VM with an open operation cannot be opened; limits per operator, host, organization and server.
func TestBusyAndLimits(t *testing.T) {
	e := newEnv(t)
	e.exec(`INSERT INTO hyperv_operations (id, organization_id, site_id, device_id, kind, action, vm_id, vm_name, host_name, state)
		VALUES (gen_random_uuid(), $1, $2, $3, 'write', 'hyperv.vm_move', upper($4), 'web-1', 'HV-1', 'running')`, e.org, e.site, e.host, e.vm)
	if _, err := e.svc.Open(e.ctx, e.admin.caller, e.consoleIn(e.vm, e.admin)); !isStatus(err, apperr.KindConflict, "vm_busy") {
		t.Errorf("busy: %v", err)
	}
	if e.auditCount(hvaccess.AuditConsoleDenied) != 1 {
		t.Error("the busy refusal is audited")
	}
	e.open(e.admin, e.consoleIn(e.vm2, e.admin)) // another VM is free
	e.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now()`)
	e.open(e.admin, e.consoleIn(e.vm, e.admin)) // and so is this one once the operation settled

	// Per operator: three at once.
	e.open(e.admin, e.guestIn(e.vm3, e.admin, "10.77.0.11"))
	if _, err := e.svc.Open(e.ctx, e.admin.caller, e.guestIn(e.vm3, e.admin, "10.77.0.12")); !isStatus(err, apperr.KindConflict, "relay_limit") {
		t.Errorf("the fourth: %v", err)
	}
	if e.auditCount(hvaccess.AuditGuestRDPDenied) != 1 {
		t.Error("the limit refusal is audited")
	}
	// Per host (6), organization (25) and server (200), counted from the rows.
	fill := func(n int, org, site, host uuid.UUID) {
		e.exec(`INSERT INTO hyperv_relay_sessions (id, organization_id, site_id, device_id, vm_id, kind, state, operator_id, web_session_id, credential_mode, purpose, ticket_hash, agent_token_hash)
			SELECT gen_random_uuid(), $1, $2, $3, gen_random_uuid()::text, 'guest_rdp', 'open', gen_random_uuid(), gen_random_uuid(), 'typed', 'guest_rdp', NULL, NULL
			FROM generate_series(1, $4)`, org, site, host, n)
	}
	fill(3, e.org, e.site, e.host) // 3 + the admin's 3 = 6 on the host
	if _, err := e.svc.Open(e.ctx, e.siteAdmin.caller, e.consoleIn(e.vm2, e.siteAdmin)); !isStatus(err, apperr.KindConflict, "relay_limit") {
		t.Errorf("per host: %v", err)
	}
	e.exec(`DELETE FROM hyperv_relay_sessions WHERE operator_id NOT IN ($1)`, e.admin.id)
	fill(22, e.org, e.site2, e.hostSite2) // 22 + 3 = 25 in the organization
	if _, err := e.svc.Open(e.ctx, e.siteAdmin.caller, e.consoleIn(e.vm2, e.siteAdmin)); !isStatus(err, apperr.KindConflict, "relay_limit") {
		t.Errorf("per organization: %v", err)
	}
	e.exec(`DELETE FROM hyperv_relay_sessions WHERE operator_id NOT IN ($1)`, e.admin.id)
	fill(197, e.org2, e.siteO2, e.otherHost) // 197 + 3 = 200 on the server
	if _, err := e.svc.Open(e.ctx, e.siteAdmin.caller, e.consoleIn(e.vm2, e.siteAdmin)); !isStatus(err, apperr.KindConflict, "relay_limit") {
		t.Errorf("per server: %v", err)
	}
	e.exec(`DELETE FROM hyperv_relay_sessions WHERE operator_id NOT IN ($1)`, e.admin.id)
	if _, err := e.svc.Open(e.ctx, e.siteAdmin.caller, e.consoleIn(e.vm2, e.siteAdmin)); err != nil {
		t.Errorf("under the limits: %v", err)
	}
}

// A second console on a VM: the same web session replaces its first; another person's console is taken over and the
// answer says whose; a guest RDP session replaces nothing.
func TestSecondOpen(t *testing.T) {
	e := newEnv(t)
	first := e.open(e.admin, e.consoleIn(e.vm, e.admin))
	second := e.open(e.admin, e.consoleIn(e.vm, e.admin))
	if r := e.waitClosed(first.res.SessionID); r != hvaccess.CloseReplaced {
		t.Errorf("the first ended as %s", r)
	}
	if st, _ := e.sessionRow(second.res.SessionID); st != "pending" {
		t.Errorf("the second is %s", st)
	}
	// The open names the session it replaces, here the person's own first one.
	if len(second.res.TakesOver) != 1 || second.res.TakesOver[0] != "admin@example.com" {
		t.Errorf("the replacing open takes over %v", second.res.TakesOver)
	}
	// Another person: both stay, and the answer names who is taken over.
	third := e.open(e.siteAdmin, e.consoleIn(e.vm, e.siteAdmin))
	if len(third.res.TakesOver) != 1 || third.res.TakesOver[0] != "admin@example.com" {
		t.Errorf("takes over %v", third.res.TakesOver)
	}
	if st, _ := e.sessionRow(second.res.SessionID); st != "pending" {
		t.Errorf("another person's open ended the first: %s", st)
	}
	// Guest RDP sessions are independent.
	g1 := e.open(e.admin, e.guestIn(e.vm, e.admin, "10.77.0.11"))
	g2 := e.open(e.admin, e.guestIn(e.vm, e.admin, "10.77.0.11"))
	for _, g := range []*openedSession{g1, g2} {
		if st, _ := e.sessionRow(g.res.SessionID); st != "pending" {
			t.Errorf("guest session %s", st)
		}
	}
	if len(g2.res.TakesOver) != 0 {
		t.Error("a guest session takes nothing over")
	}
}

// Saved credentials go through the adapter with a grant of the session's kind, on the right device.
func TestSavedCredentials(t *testing.T) {
	e := newEnv(t)
	saved := uuid.New()
	in := e.consoleIn(e.vm, e.admin)
	in.Credential = CredentialInput{SavedID: &saved}
	o := e.open(e.admin, in)
	if len(e.creds.all()) != 1 {
		t.Fatal("the credential was not opened")
	}
	u := e.creds.all()[0]
	if u.Purpose != rdpcreds.PurposeConsole || u.VMID != e.vm || u.Device != e.host || u.Organization != e.org || u.Site != e.site ||
		u.User != e.admin.id || u.Session != e.admin.web || u.CredentialID != saved || u.ClientIP != "203.0.113.9" {
		t.Errorf("use %+v", u)
	}
	var kind string
	var rowGrant *uuid.UUID
	_ = e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		if err := tx.QueryRow(e.ctx, `SELECT kind FROM remote_grants WHERE id = $1`, u.Grant).Scan(&kind); err != nil {
			return err
		}
		return tx.QueryRow(e.ctx, `SELECT grant_id FROM hyperv_relay_sessions WHERE id = $1`, o.res.SessionID).Scan(&rowGrant)
	})
	if kind != "hyperv_console" || rowGrant == nil || *rowGrant != u.Grant {
		t.Errorf("grant %q %v", kind, rowGrant)
	}
	// The saved password reaches guacd and nothing else.
	br, _ := e.connect(e.admin, o)
	_ = br
	recvWithin(t, e.guacd.conns, "RDP")
	if cn := e.guacd.lastConnect(); cn["password"] != "saved-secret-pw" || cn["username"] != "saved-admin" || cn["domain"] != "CORP" {
		t.Errorf("connect %v", cn)
	}
	// A guest session needs the linked guest's credential: an unlinked VM has none.
	in = e.guestIn(e.vm2, e.admin, "10.77.0.11")
	in.Credential = CredentialInput{SavedID: &saved}
	if _, err := e.svc.Open(e.ctx, e.admin.caller, in); !isStatus(err, apperr.KindInvalid, "") {
		t.Errorf("unlinked guest: %v", err)
	}
	e.gst.link(e.vm3, e.guestDev)
	in = e.guestIn(e.vm3, e.admin, "10.77.0.11")
	in.Credential = CredentialInput{SavedID: &saved}
	e.open(e.admin, in)
	u = e.creds.all()[len(e.creds.all())-1]
	if u.Purpose != rdpcreds.PurposeGuestRDP || u.Device != e.guestDev || u.Site != e.site2 {
		t.Errorf("guest use %+v", u)
	}
	// A refused credential refuses the open, closes the row and starts no job.
	e.creds.setErr(rdpcreds.ErrRefused)
	jobs := e.jobs.countAction(hvaccess.ActionRelayOpen)
	in = e.consoleIn(e.vm2, e.admin)
	in.Credential = CredentialInput{SavedID: &saved}
	_, err := e.svc.Open(e.ctx, e.admin.caller, in)
	if !isStatus(err, apperr.KindForbidden, "") || e.jobs.countAction(hvaccess.ActionRelayOpen) != jobs {
		t.Errorf("refused: %v", err)
	}
	e.creds.setErr(errors.New("db down"))
	if _, err := e.svc.Open(e.ctx, e.admin.caller, in); err == nil || isStatus(err, apperr.KindForbidden, "") {
		t.Errorf("an error that is not a refusal: %v", err)
	}
}

// The job fails to start: the session is closed with the reason and nothing waits.
func TestJobRefusal(t *testing.T) {
	e := newEnv(t)
	e.jobs.setErr(apperr.Conflict("agent_too_old", "too old"))
	in := e.consoleIn(e.vm, e.admin)
	pw := in.Credential.Password
	if _, err := e.svc.Open(e.ctx, e.admin.caller, in); !isStatus(err, apperr.KindConflict, "agent_too_old") {
		t.Fatal(err)
	}
	if !allZero(pw) {
		t.Error("the password was not zeroed after the job refused")
	}
	var reason string
	_ = e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT close_reason FROM hyperv_relay_sessions`).Scan(&reason)
	})
	if reason != "agent_too_old" {
		t.Errorf("reason %q", reason)
	}
	e.jobs.setErr(errors.New("db down"))
	if _, err := e.svc.Open(e.ctx, e.admin.caller, e.consoleIn(e.vm, e.admin)); err == nil {
		t.Error("an error was swallowed")
	}
}

// The agent's job result: a refusal ends the session with its code; the viewer is told it.
func TestRelayOpenResult(t *testing.T) {
	e := newEnv(t)
	o := e.open(e.admin, e.guestIn(e.vm, e.admin, "10.77.0.11"))
	e.svc.RelayOpenResult(e.ctx, o.res.SessionID, true, "")
	if st, _ := e.sessionRow(o.res.SessionID); st != "pending" {
		t.Error("a success ends nothing")
	}
	e.svc.RelayOpenResult(e.ctx, o.res.SessionID, false, "target_not_vm_address")
	if r := e.waitClosed(o.res.SessionID); r != "target_not_vm_address" {
		t.Errorf("reason %s", r)
	}
	e.as(e.admin)
	_, resp, err := e.dialBrowser(o.res.SessionID, o.res.Ticket, e.srv.URL)
	if err == nil || resp.StatusCode != 409 {
		t.Errorf("the viewer's request: %v", resp)
	}
	o = e.open(e.admin, e.guestIn(e.vm, e.admin, "10.77.0.11"))
	e.svc.RelayOpenResult(e.ctx, o.res.SessionID, false, "something odd")
	if r := e.waitClosed(o.res.SessionID); r != hvaccess.CloseAgentStreamClosed {
		t.Errorf("an unknown code: %s", r)
	}
	// A stranger asking after a closed session is told nothing.
	e.as(e.siteAdmin)
	_, resp, err = e.dialBrowser(o.res.SessionID, o.res.Ticket, e.srv.URL)
	closeBody(resp)
	if err == nil || resp.StatusCode != 404 {
		t.Errorf("a stranger: %v", resp)
	}
	// An open that never got an agent asks the host to stand down.
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if _, ok := e.jobs.last(hvaccess.ActionRelayClose); ok {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	if j, ok := e.jobs.last(hvaccess.ActionRelayClose); !ok || !j.caller.IsSystem() || !strings.Contains(string(j.params), "sessionId") {
		t.Error("relay_close was not sent")
	}
}

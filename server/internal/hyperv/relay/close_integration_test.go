//go:build integration

package relay

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// An open session on a fast watch, for the rules that end it.
func (e *env) openSession() (*openedSession, *fakeBrowser) {
	e.t.Helper()
	o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
	br, _ := e.connect(e.admin, o)
	recvWithin(e.t, e.guacd.conns, "RDP")
	for i := 0; i < 100; i++ {
		if st, _ := e.sessionRow(o.res.SessionID); st == "open" {
			break
		}
		time.Sleep(50 * time.Millisecond)
	}
	return o, br
}

func TestSessionEndsByRule(t *testing.T) {
	old := watchEvery.get()
	watchEvery.set(100 * time.Millisecond)
	t.Cleanup(func() { watchEvery.set(old) })
	type tc struct {
		name, want string
		act        func(e *env, o *openedSession)
	}
	e := newEnv(t)
	reset := func() {
		e.exec(`UPDATE users SET status = 'active'`)
		e.exec(`UPDATE sessions SET revoked_at = NULL, expires_at = now() + interval '8 hours'`)
		e.setState("", "")
	}
	for _, c := range []tc{
		{"idle", hvaccess.CloseIdle, func(e *env, o *openedSession) {
			e.svc.get(o.res.SessionID).activity.Store(time.Now().Add(-31 * time.Minute).UnixNano())
		}},
		{"hard timeout", hvaccess.CloseHardTimeout, func(e *env, o *openedSession) {
			e.svc.get(o.res.SessionID).created.Store(time.Now().Add(-9 * time.Hour).UnixNano())
		}},
		{"web session revoked", hvaccess.CloseSessionRevoked, func(e *env, o *openedSession) {
			e.exec(`UPDATE sessions SET revoked_at = now() WHERE id = $1`, e.admin.web)
		}},
		{"web session expired", hvaccess.CloseSessionRevoked, func(e *env, o *openedSession) {
			e.exec(`UPDATE sessions SET expires_at = now() - interval '1 minute' WHERE id = $1`, e.admin.web)
		}},
		{"user disabled", hvaccess.CloseUserDisabled, func(e *env, o *openedSession) {
			e.exec(`UPDATE users SET status = 'disabled' WHERE id = $1`, e.admin.id)
		}},
		{"vm stopped", hvaccess.CloseVMStopped, func(e *env, o *openedSession) { e.setState(e.vm, "off") }},
		// ADR-0104: the host device moves to another organization; the move calls this after it commits.
		{"host moved to another organization", hvaccess.CloseDeviceMoved, func(e *env, o *openedSession) {
			e.svc.EndForDevices(e.ctx, []uuid.UUID{e.host})
		}},
		{"vm moved", hvaccess.CloseVMMoved, func(e *env, o *openedSession) {
			e.setInventory(e.host, [3]string{e.vm2, "db-1", "running"})
		}},
	} {
		t.Run(c.name, func(t *testing.T) {
			reset()
			o, br := e.openSession()
			c.act(e, o)
			if r := e.waitClosed(o.res.SessionID); r != c.want {
				t.Errorf("reason %s, want %s", r, c.want)
			}
			if code, _ := br.closeCode(t); int(code) != int(wsCode(c.want)) {
				t.Errorf("code %d", code)
			}
		})
	}
	t.Run("a session within every rule stays", func(t *testing.T) {
		reset()
		o, _ := e.openSession()
		time.Sleep(500 * time.Millisecond)
		if st, _ := e.sessionRow(o.res.SessionID); st != "open" {
			t.Errorf("state %s", st)
		}
	})
}

// The settings are what the rules read.
func TestSettingsChangeTheRules(t *testing.T) {
	e := newEnv(t)
	st, err := e.svc.Settings(e.ctx)
	if err != nil || st.IdleMinutes != 30 || st.MaxHours != 8 || st.BridgeRange != DefaultBridgeRange {
		t.Fatalf("defaults %+v %v", st, err)
	}
	root := e.person("root@example.com", rbacSuper())
	got, err := e.svc.SetSettings(e.ctx, root.caller, Settings{IdleMinutes: 5, MaxHours: 2, BridgeRange: "46000-46100"})
	if err != nil || got.IdleMinutes != 5 {
		t.Fatal(got, err)
	}
	if st, _ := e.svc.Settings(e.ctx); st.IdleMinutes != 5 || st.MaxHours != 2 || st.BridgeRange != "46000-46100" {
		t.Errorf("stored %+v", st)
	}
	if e.auditCount(AuditSettingsChanged) != 1 {
		t.Error("the change is audited")
	}
	for _, bad := range []Settings{{0, 2, "46000-46100"}, {241, 2, "46000-46100"}, {5, 0, "46000-46100"}, {5, 25, "46000-46100"}, {5, 2, "46000"}, {5, 2, "100-200"}, {5, 2, "46000-46005"}, {5, 2, "x-y"}} {
		if _, err := e.svc.SetSettings(e.ctx, root.caller, bad); !isStatus(err, apperr.KindInvalid, "") {
			t.Errorf("%+v: %v", bad, err)
		}
	}
	if _, err := e.svc.SetSettings(e.ctx, e.admin.caller, Settings{5, 2, "46000-46100"}); !isStatus(err, apperr.KindForbidden, "") {
		t.Errorf("an organization administrator changed a platform setting: %v", err)
	}
	// An out-of-range stored value falls back to the default.
	e.exec(`UPDATE settings SET value = '9999' WHERE key = $1`, SettingIdleMinutes)
	e.exec(`UPDATE settings SET value = '"nonsense"' WHERE key = $1`, SettingBridgeRange)
	if st, _ := e.svc.Settings(e.ctx); st.IdleMinutes != 30 || st.BridgeRange != DefaultBridgeRange {
		t.Errorf("fallback %+v", st)
	}
	// The organization's clipboard choice needs org.manage there, and is audited.
	if err := e.svc.SetGuestClipboard(e.ctx, e.tech.caller, e.org, true); !isStatus(err, apperr.KindForbidden, "") {
		t.Errorf("a technician: %v", err)
	}
	if err := e.svc.SetGuestClipboard(e.ctx, e.other.caller, e.org, true); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("another organization's administrator: %v", err)
	}
	if err := e.svc.SetGuestClipboard(e.ctx, e.admin.caller, e.org, true); err != nil {
		t.Fatal(err)
	}
	if on, err := e.svc.GuestClipboardFor(e.ctx, e.admin.caller, e.org); err != nil || !on {
		t.Errorf("clipboard %v %v", on, err)
	}
	if _, err := e.svc.GuestClipboardFor(e.ctx, e.other.caller, e.org); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("another organization reads the setting: %v", err)
	}
	if err := e.svc.SetGuestClipboard(e.ctx, e.admin.caller, e.org, false); err != nil || e.auditCount(AuditClipboardChanged) != 2 {
		t.Error("turned off and audited")
	}
}

// Ending a session: its owner, anyone with hyperv.manage, and nobody else.
func TestEnd(t *testing.T) {
	e := newEnv(t)
	mine := e.open(e.siteAdmin, e.consoleIn(e.vm, e.siteAdmin))
	if err := e.svc.End(e.ctx, e.siteAdmin.caller, e.host, mine.res.SessionID); err != nil {
		t.Fatal(err)
	}
	if r := e.waitClosed(mine.res.SessionID); r != hvaccess.CloseOperatorEnded {
		t.Errorf("reason %s", r)
	}
	theirs := e.open(e.siteAdmin, e.consoleIn(e.vm2, e.siteAdmin))
	// A technician (view only, not the owner) cannot see it ended; an administrator with hyperv.manage can.
	if err := e.svc.End(e.ctx, e.tech.caller, e.host, theirs.res.SessionID); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("a technician: %v", err)
	}
	if err := e.svc.End(e.ctx, e.other.caller, e.host, theirs.res.SessionID); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("another organization: %v", err)
	}
	if err := e.svc.End(e.ctx, e.admin.caller, e.hostSite2, theirs.res.SessionID); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("a session of another host: %v", err)
	}
	if err := e.svc.End(e.ctx, e.admin.caller, e.host, theirs.res.SessionID); err != nil {
		t.Fatal(err)
	}
	if r := e.waitClosed(theirs.res.SessionID); r != hvaccess.CloseManageEnded {
		t.Errorf("reason %s", r)
	}
	if err := e.svc.End(e.ctx, e.admin.caller, e.host, theirs.res.SessionID); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("a closed session: %v", err)
	}
	if e.auditCount(hvaccess.AuditSessionEnd) != 2 {
		t.Errorf("end records: %d", e.auditCount(hvaccess.AuditSessionEnd))
	}
}

// The server stopping, a restart and orphaned rows.
func TestShutdownAndReaper(t *testing.T) {
	e := newEnv(t)
	o, br := e.openSession()
	ctx, cancel := context.WithTimeout(e.ctx, 5*time.Second)
	defer cancel()
	e.svc.Shutdown(ctx)
	if r := e.waitClosed(o.res.SessionID); r != hvaccess.CloseServerStopping {
		t.Errorf("reason %s", r)
	}
	if code, _ := br.closeCode(t); code != 1001 {
		t.Errorf("code %d", code)
	}
	if n := e.svc.liveCount(); n != 0 {
		t.Errorf("%d sessions held after shutdown", n)
	}
}

func TestReaper(t *testing.T) {
	e := newEnv(t)
	row := func(state string, age string, ping string) uuid.UUID {
		id := uuid.New()
		e.exec(`INSERT INTO hyperv_relay_sessions (id, organization_id, site_id, device_id, vm_id, kind, state, operator_id, web_session_id, credential_mode, purpose, created_at, opened_at, last_ping_at)
			VALUES ($1, $2, $3, $4, gen_random_uuid()::text, 'console', $5, $6, $6, 'typed', 'console', now() - $7::interval,
			CASE WHEN $5 = 'open' THEN now() - $7::interval END, CASE WHEN $5 = 'open' THEN now() - $8::interval END)`,
			id, e.org, e.site, e.host, state, e.admin.id, age, ping)
		return id
	}
	young := row("pending", "10 seconds", "0")
	old := row("pending", "60 seconds", "0")
	lost := row("open", "10 minutes", "3 minutes")
	fresh := row("open", "10 minutes", "10 seconds")
	n, err := e.svc.reapOrphans(e.ctx, false)
	if err != nil || n != 2 {
		t.Fatalf("reaped %d %v", n, err)
	}
	for id, want := range map[uuid.UUID]string{old: "setup_timeout", lost: "agent_lost"} {
		if r := e.waitClosed(id); r != want {
			t.Errorf("reason %s, want %s", r, want)
		}
	}
	for _, id := range []uuid.UUID{young, fresh} {
		if st, _ := e.sessionRow(id); st == "closed" {
			t.Error("a live row was closed")
		}
	}
	// On start, every open or pending row is closed: the last run is over.
	if n, err := e.svc.reapOrphans(e.ctx, true); err != nil || n != 2 {
		t.Fatalf("at start %d %v", n, err)
	}
	for _, id := range []uuid.UUID{young, fresh} {
		if r := e.waitClosed(id); r != hvaccess.CloseServerRestarted {
			t.Errorf("reason %s", r)
		}
	}
	// Closing an already closed row writes nothing more.
	before := e.auditCount(hvaccess.AuditConsoleClose)
	e.svc.endByID(e.ctx, young, hvaccess.CloseIdle)
	if e.auditCount(hvaccess.AuditConsoleClose) != before {
		t.Error("a second close was audited")
	}
	// The pending one with a live session in memory is ended through it, so its ends close too.
	o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
	e.exec(`UPDATE hyperv_relay_sessions SET created_at = now() - interval '60 seconds' WHERE id = $1`, o.res.SessionID)
	if _, err := e.svc.reapOrphans(e.ctx, false); err != nil {
		t.Fatal(err)
	}
	if r := e.waitClosed(o.res.SessionID); r != hvaccess.CloseSetupTimeout || e.svc.get(o.res.SessionID) != nil {
		t.Errorf("reason %s", r)
	}
	// Run closes the rows of the last run at once and stops with its context.
	stale := row("open", "1 hour", "1 hour")
	ctx, cancel := context.WithCancel(e.ctx)
	done := make(chan struct{})
	go func() { e.svc.Run(ctx); close(done) }()
	if r := e.waitClosed(stale); r != hvaccess.CloseServerRestarted {
		t.Errorf("reason %s", r)
	}
	cancel()
	recvWithin(t, done, "Run to stop")
}

func TestPurge(t *testing.T) {
	e := newEnv(t)
	ins := func(age string) uuid.UUID {
		id := uuid.New()
		e.exec(`INSERT INTO hyperv_relay_sessions (id, organization_id, site_id, device_id, vm_id, kind, state, operator_id, web_session_id, credential_mode, purpose, closed_at, close_reason)
			VALUES ($1, $2, $3, $4, gen_random_uuid()::text, 'console', 'closed', $5, $5, 'typed', 'console', now() - $6::interval, 'idle')`, id, e.org, e.site, e.host, e.admin.id, age)
		return id
	}
	old, recent := ins("91 days"), ins("89 days")
	n, err := e.svc.PurgeClosed(e.ctx)
	if err != nil || n != 1 {
		t.Fatalf("purged %d %v", n, err)
	}
	if _, r := e.sessionRowMaybe(old); r {
		t.Error("the old row is still there")
	}
	if _, r := e.sessionRowMaybe(recent); !r {
		t.Error("the recent row was purged")
	}
}

func (e *env) sessionRowMaybe(id uuid.UUID) (string, bool) {
	var st string
	err := e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT state FROM hyperv_relay_sessions WHERE id = $1`, id).Scan(&st)
	})
	return st, err == nil
}

// Row-level security, the list, and no secret anywhere.
func TestIsolationAndNoSecrets(t *testing.T) {
	e := newEnv(t)
	o, _ := e.openSession()
	g := e.open(e.admin, e.guestIn(e.vm2, e.admin, "10.77.0.11"))
	_ = g
	// The caller's own scope sees the rows; another organization's does not.
	count := func(p *person) (n int) {
		_ = e.db.ReadTx(e.ctx, p.caller.Scope, func(tx pgx.Tx) error {
			return tx.QueryRow(e.ctx, `SELECT count(*) FROM hyperv_relay_sessions`).Scan(&n)
		})
		return
	}
	if count(e.admin) != 2 || count(e.other) != 0 || count(e.siteAdmin) != 2 {
		t.Errorf("rows seen: %d %d %d", count(e.admin), count(e.other), count(e.siteAdmin))
	}
	if err := e.db.InTx(e.ctx, e.other.caller.Scope, func(tx pgx.Tx) error {
		_, err := tx.Exec(e.ctx, `UPDATE hyperv_relay_sessions SET close_reason = NULL`)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	// A site administrator of the other site sees nothing of this host's sessions through the API either.
	tech2 := e.person("site2@example.com", rbacSiteAdmin(e.org, e.site2))
	if _, err := e.svc.List(e.ctx, tech2.caller, e.host, 10); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("another site's list: %v", err)
	}
	if _, err := e.svc.List(e.ctx, e.other.caller, e.host, 10); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("another organization's list: %v", err)
	}
	if items, err := e.svc.List(e.ctx, e.tech.caller, e.host, 10); err != nil || len(items) != 2 || items[0].Mine {
		t.Errorf("a technician sees the sessions of the host, not as theirs: %v %v", items, err)
	}
	// Nothing sensitive in any row, audit record or log: the password, the typed account, the ticket, the token.
	_ = o
	e.svc.endByID(e.ctx, o.res.SessionID, hvaccess.CloseOperatorEnded)
	e.waitClosed(o.res.SessionID)
	secrets := []string{"hunter2-console-pw", "guest-typed-pw", "hvadmin", "guestadmin", o.res.Ticket, o.token, g.res.Ticket, g.token}
	var dump string
	_ = e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT coalesce((SELECT string_agg(r::text, ' ') FROM hyperv_relay_sessions r), '') || ' ' ||
			coalesce((SELECT string_agg(a::text, ' ') FROM audit_log a), '') || ' ' || coalesce((SELECT string_agg(r::text, ' ') FROM remote_grants r), '')`).Scan(&dump)
	})
	for _, s := range secrets {
		if strings.Contains(dump, s) {
			t.Errorf("%q is in a row", s)
		}
		if strings.Contains(e.logs.String(), s) {
			t.Errorf("%q is in the log", s)
		}
	}
	// The table has no column that could hold one.
	var cols []string
	_ = e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(e.ctx, `SELECT column_name FROM information_schema.columns WHERE table_name = 'hyperv_relay_sessions'`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var c string
			_ = rows.Scan(&c)
			cols = append(cols, c)
		}
		return nil
	})
	for _, c := range cols {
		if strings.Contains(c, "password") || strings.Contains(c, "secret") || strings.Contains(c, "key") || (strings.Contains(c, "token") && !strings.HasSuffix(c, "_hash")) || (strings.Contains(c, "ticket") && !strings.HasSuffix(c, "_hash")) {
			t.Errorf("column %s", c)
		}
	}
	if len(cols) != len(hvaccess.ColumnsHypervRelaySessions) {
		t.Errorf("columns %v differ from the contract's %v", cols, hvaccess.ColumnsHypervRelaySessions)
	}
}

func TestRDPFile(t *testing.T) {
	e := newEnv(t)
	body, name, err := e.svc.ConsoleRDPFile(e.ctx, e.admin.caller, e.host, strings.ToUpper(e.vm), "10.1.2.3", "CORP\\hvadmin")
	if err != nil || name != "web-1.rdp" {
		t.Fatal(name, err)
	}
	want := "full address:s:10.1.2.3\r\nserver port:i:2179\r\npcb:s:" + e.vm + "\r\nnegotiate security layer:i:0\r\nprompt for credentials:i:1\r\nusername:s:CORP\\hvadmin\r\n"
	if string(body) != want {
		t.Errorf("file %q", body)
	}
	if e.auditCount(hvaccess.AuditConsoleRDPFile) != 1 {
		t.Error("the download is audited")
	}
	if _, _, err := e.svc.ConsoleRDPFile(e.ctx, e.tech.caller, e.host, e.vm, "10.1.2.3", ""); !isStatus(err, apperr.KindForbidden, "") {
		t.Errorf("a technician: %v", err)
	}
	if _, _, err := e.svc.ConsoleRDPFile(e.ctx, e.admin.caller, e.host, e.vmOff, "10.1.2.3", ""); !isStatus(err, apperr.KindConflict, "vm_not_running") {
		t.Errorf("an off VM: %v", err)
	}
	for _, bad := range [][3]string{{"x", "10.1.2.3", ""}, {e.vm, "bad host!", ""}, {e.vm, "10.1.2.3", "a\r\nb"}} {
		if _, _, err := e.svc.ConsoleRDPFile(e.ctx, e.admin.caller, e.host, bad[0], bad[1], bad[2]); !isStatus(err, apperr.KindInvalid, "") {
			t.Errorf("%v: %v", bad, err)
		}
	}
	if _, _, err := e.svc.ConsoleRDPFile(e.ctx, e.other.caller, e.host, e.vm, "10.1.2.3", ""); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("another organization: %v", err)
	}
}

// A host that moves to another organization ends both kinds of its open sessions, each with its audit line, and leaves a session
// of another host alone.
func TestHostMovedEndsItsSessionsWithAnAuditLine(t *testing.T) {
	e := newEnv(t)
	o, br := e.openSession()
	before := e.auditCount(hvaccess.AuditConsoleClose)
	e.svc.EndForDevices(e.ctx, []uuid.UUID{uuid.New()})
	time.Sleep(200 * time.Millisecond)
	if st, _ := e.sessionRow(o.res.SessionID); st != "open" {
		t.Fatalf("another host's move ended this session: %s", st)
	}
	e.svc.EndForDevices(e.ctx, []uuid.UUID{e.host})
	if r := e.waitClosed(o.res.SessionID); r != hvaccess.CloseDeviceMoved {
		t.Fatalf("reason %s", r)
	}
	if code, text := br.closeCode(t); int(code) != int(wsCode(hvaccess.CloseDeviceMoved)) || text == "" {
		t.Errorf("close %d %q", code, text)
	}
	if got := e.auditCount(hvaccess.AuditConsoleClose); got != before+1 {
		t.Errorf("close audit rows %d, want %d", got, before+1)
	}
}

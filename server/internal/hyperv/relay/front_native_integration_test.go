//go:build integration

//nolint:bodyclose
package relay

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"io"
	"net/netip"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The lifecycle of the native front end (ADR-0107, "Lifecycle"; the plan's section 13): a fake-clock test for each row. The
// service's clock is a variable, so a test moves time instead of waiting for it.

// fakeClock is a clock a test moves.
type fakeClock struct {
	mu   sync.Mutex
	base time.Time
	off  time.Duration
}

func (c *fakeClock) now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.base.Add(c.off)
}

func (c *fakeClock) set(d time.Duration) {
	c.mu.Lock()
	c.off = d
	c.mu.Unlock()
}

// withClock puts a fake clock in the service, starting at the real time.
func (e *env) withClock() *fakeClock {
	c := &fakeClock{base: time.Now()}
	e.svc.now = c.now
	return c
}

// rdpDevice makes a Windows computer whose agent lists the device relay capability.
func (e *env) rdpDevice(org, site uuid.UUID, name string) uuid.UUID {
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return e.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_version, agent_accepts_build, agent_accepts)
		VALUES ($1, $2, $3, $3, 'windows', $4, now(), '1.0.0-rc.33', '1.0.0-rc.33', ARRAY[$5]::text[]) RETURNING id`, org, site, name, key, hvaccess.CapabilityRDPRelay)
}

// nativeRow is a download's answer and the token it made.
type nativeRow struct {
	res  *NativeOpened
	hash []byte
}

func (e *env) nativeIn(p *person, kind string, host uuid.UUID, vm string, expires time.Time) (NativeInput, []byte) {
	h := make([]byte, 32)
	_, _ = rand.Read(h)
	hash := sha256.Sum256(h)
	return NativeInput{Host: host, VMID: vm, Kind: kind, WebSession: p.web, TokenHash: hash[:], TokenExpires: expires, DownloadAddress: "203.0.113.9"}, hash[:]
}

func (e *env) nativeOpen(p *person, in NativeInput, hash []byte) nativeRow {
	e.t.Helper()
	if in.Kind == hvaccess.KindGuestRDP && in.Address != "" {
		e.seedFacts(in.VMID, in.Address) // the server refuses a guest address it has no console_info for
	}
	res, err := e.svc.OpenNative(e.ctx, p.caller, in)
	if err != nil {
		e.t.Fatalf("open native: %v", err)
	}
	return nativeRow{res: res, hash: hash}
}

// redeem is the gateway's tunnel create.
func (e *env) redeem(r nativeRow) (*NativeSession, error) {
	return e.svc.RedeemNative(e.ctx, r.hash, netip.MustParseAddr("203.0.113.9"), "OPERATOR-PC")
}

// attached is a native session joined to its agent: the session, the client end of the pipe, the agent.
type attached struct {
	ns    *NativeSession
	conn  Conn
	agent *fakeAgent
	job   startedJob
	p     relayParams
}

// attach redeems the row, attaches (the channel create) and plays the agent: it dials the stream with the job's token and says
// ready. It fails the test when anything on the way fails.
func (e *env) attach(r nativeRow, host uuid.UUID) *attached {
	e.t.Helper()
	ns, err := e.redeem(r)
	if err != nil {
		e.t.Fatalf("redeem: %v", err)
	}
	type result struct {
		c   Conn
		err error
	}
	done := make(chan result, 1)
	before := e.jobs.count()
	go func() {
		c, err := ns.Attach(e.ctx, "some-other-host", 3390)
		done <- result{c, err}
	}()
	var job startedJob
	for i := 0; i < 100; i++ {
		if e.jobs.count() > before {
			e.jobs.mu.Lock()
			job = e.jobs.starts[len(e.jobs.starts)-1]
			e.jobs.mu.Unlock()
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	if job.action == "" {
		e.t.Fatal("no job at the channel create")
	}
	var rp relayParams
	if err := json.Unmarshal(job.params, &rp); err != nil {
		e.t.Fatal(err)
	}
	e.mu.Lock()
	e.device = host
	e.mu.Unlock()
	ag, resp, err := e.dialAgent(r.res.SessionID, rp.Token, true)
	closeBody(resp)
	if err != nil {
		e.t.Fatalf("agent: %v", err)
	}
	ag.control(e.t, hvaccess.ControlFrame{T: hvaccess.ControlReady})
	select {
	case res := <-done:
		if res.err != nil {
			e.t.Fatalf("attach: %v", res.err)
		}
		return &attached{ns: ns, conn: res.c, agent: ag, job: job, p: rp}
	case <-time.After(5 * time.Second):
		e.t.Fatal("attach did not return")
		return nil
	}
}

// Row: pending row reaped. A native row has its token's life plus 30 seconds; a browser row 45 seconds after it was made.
func TestNativePendingRowSurvivesTheBrowserReaper(t *testing.T) {
	e := newEnv(t)
	clk := e.withClock()
	var closedWith []string
	var mu sync.Mutex
	e.svc.OnNativeClosed(func(_ context.Context, s Session, reason string) {
		mu.Lock()
		closedWith = append(closedWith, s.Kind+":"+reason)
		mu.Unlock()
	})
	in, hash := e.nativeIn(e.admin, hvaccess.KindConsole, e.host, e.vm, clk.now().Add(120*time.Second))
	r := e.nativeOpen(e.admin, in, hash)
	if e.jobs.count() != 0 {
		t.Fatal("a download pushed a job")
	}
	// At 100 seconds a browser row would be gone; the native row waits for its token.
	clk.set(100 * time.Second)
	if n, err := e.svc.reapOrphans(e.ctx, false); err != nil || n != 0 {
		t.Fatalf("reaped %d %v at 100 s", n, err)
	}
	// At the expiry plus 29 seconds it still waits; past the 30 it is not_connected.
	clk.set(149 * time.Second)
	if n, _ := e.svc.reapOrphans(e.ctx, false); n != 0 {
		t.Fatalf("reaped %d at the expiry plus 29 s", n)
	}
	clk.set(151 * time.Second)
	if n, err := e.svc.reapOrphans(e.ctx, false); err != nil || n != 1 {
		t.Fatalf("reaped %d %v at the expiry plus 31 s", n, err)
	}
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseNotConnected {
		t.Errorf("reason %q", got)
	}
	if e.jobs.count() != 0 {
		t.Error("a session that never got a job asked the agent to stand down")
	}
	mu.Lock()
	defer mu.Unlock()
	if len(closedWith) != 1 || closedWith[0] != "console:not_connected" {
		t.Errorf("the close hook (the temporary account's removal) saw %v", closedWith)
	}
	// The browser's row, for contrast: 46 seconds is enough.
	o := e.open(e.admin, e.consoleIn(e.vm2, e.admin))
	clk.set(151*time.Second + 46*time.Second)
	if n, _ := e.svc.reapOrphans(e.ctx, false); n < 1 {
		t.Error("a browser row older than 45 s was not reaped")
	}
	if got := e.waitClosed(o.res.SessionID); got != hvaccess.CloseSetupTimeout {
		t.Errorf("browser reason %q", got)
	}
}

// Row: redemption window. A token of 120 seconds works at 119 and is refused at 121.
func TestNativeRedemptionWindow(t *testing.T) {
	e := newEnv(t)
	clk := e.withClock()
	in, hash := e.nativeIn(e.admin, hvaccess.KindConsole, e.host, e.vm, clk.now().Add(120*time.Second))
	r := e.nativeOpen(e.admin, in, hash)
	clk.set(119 * time.Second)
	if _, err := e.redeem(r); err != nil {
		t.Fatalf("a redemption at 119 s: %v", err)
	}
	if _, err := e.redeem(r); !isDenied(err, "unknown") {
		t.Errorf("a second redemption of one token: %v", err)
	}
	clk.set(0)
	in2, hash2 := e.nativeIn(e.admin, hvaccess.KindGuestRDP, e.host, e.vm2, clk.now().Add(120*time.Second))
	in2.Address = "10.77.0.11"
	r2 := e.nativeOpen(e.admin, in2, hash2)
	clk.set(121 * time.Second)
	if _, err := e.redeem(r2); !isDenied(err, "expired") {
		t.Fatalf("a redemption at 121 s: %v", err)
	}
	if got := e.waitClosed(r2.res.SessionID); got != hvaccess.CloseNotConnected {
		t.Errorf("an expired file closed as %q", got)
	}
	if _, err := e.svc.RedeemNative(e.ctx, make([]byte, 32), netip.MustParseAddr("203.0.113.9"), ""); !isDenied(err, "unknown") {
		t.Errorf("an unknown token: %v", err)
	}
}

func isDenied(err error, reason string) bool {
	var d *NativeDenied
	return errors.As(err, &d) && d.Reason == reason
}

// Rows: agent stream token valid (45 s from agent_issued_at), guacd check at open (none), relay_open pushed (at the channel
// create), front end (the gateway's pipe), kind checks, and the data path.
func TestNativeChannelCreateAndAgentToken(t *testing.T) {
	e := newEnvWith(t, func(*env) Guacd { return Guacd{} }) // no guacd at all
	clk := e.withClock()
	if e.svc.Available() {
		t.Fatal("this server has guacd")
	}
	if _, err := e.svc.Open(e.ctx, e.admin.caller, e.consoleIn(e.vm, e.admin)); !isStatus(err, apperr.KindUnavailable, "guacd_unavailable") {
		t.Fatalf("the browser open without guacd: %v", err)
	}
	in, hash := e.nativeIn(e.admin, hvaccess.KindConsole, e.host, e.vm, clk.now().Add(120*time.Second))
	r := e.nativeOpen(e.admin, in, hash) // no guacd check: it opens
	clk.set(100 * time.Second)           // the download is long past the browser's 45 s, and the redemption is only now
	ns, err := e.redeem(r)
	if err != nil {
		t.Fatal(err)
	}
	before := e.jobs.count()
	type result struct {
		c   Conn
		err error
	}
	done := make(chan result, 1)
	go func() { c, err := ns.Attach(e.ctx, "name-from-the-client", 4444); done <- result{c, err} }()
	var job startedJob
	for i := 0; i < 100 && job.action == ""; i++ {
		if e.jobs.count() > before {
			job, _ = e.jobs.last(hvaccess.ActionRelayOpen)
		}
		time.Sleep(20 * time.Millisecond)
	}
	if job.action != hvaccess.ActionRelayOpen {
		t.Fatalf("job %q pushed at the channel create", job.action)
	}
	var rp relayParams
	_ = json.Unmarshal(job.params, &rp)
	// The target is the token's, never what the client asked for.
	if rp.Kind != hvaccess.KindConsole || rp.VMID != e.vm || rp.Address != "" || rp.Port != 0 {
		t.Errorf("the agent was told %+v", rp)
	}
	var name string
	var port *int
	if err := e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT requested_name, requested_port FROM hyperv_relay_sessions WHERE id = $1`, r.res.SessionID).Scan(&name, &port)
	}); err != nil || name != "name-from-the-client" || port == nil || *port != 4444 {
		t.Errorf("the requested name and port are recorded: %q %v %v", name, port, err)
	}
	// 44 seconds after the channel create the agent's token works; the clock moved 44 s from when it was issued at 100 s.
	clk.set(144 * time.Second)
	e.mu.Lock()
	e.device = e.host
	e.mu.Unlock()
	ag, resp, err := e.dialAgent(r.res.SessionID, rp.Token, true)
	closeBody(resp)
	if err != nil {
		t.Fatalf("the agent at 44 s after the channel create: %v", err)
	}
	ag.control(t, hvaccess.ControlFrame{T: hvaccess.ControlReady})
	res := <-done
	if res.err != nil {
		t.Fatal(res.err)
	}
	// The data path: the client's bytes reach the agent, the agent's reach the client.
	go func() { _, _ = res.c.Write([]byte("client-hello")) }()
	deadline := time.After(5 * time.Second)
	for got := ""; got != "client-hello"; {
		select {
		case f := <-ag.frames:
			if f.typ == 2 { // binary
				got = string(f.data)
			}
		case <-deadline:
			t.Fatal("the client's bytes did not reach the agent")
		}
	}
	ag.binary(t, []byte("target-hello"))
	buf := make([]byte, 32)
	n, err := res.c.Read(buf)
	if err != nil || string(buf[:n]) != "target-hello" {
		t.Fatalf("the agent's bytes to the client: %q %v", buf[:n], err)
	}
	st, _ := e.sessionRow(r.res.SessionID)
	if st != "open" {
		t.Errorf("state %s", st)
	}
	// An agent token used or older than 45 s from the channel create is refused: a second dial with the used token.
	if _, resp, err := e.dialAgent(r.res.SessionID, rp.Token, true); err == nil {
		closeBody(resp)
		t.Error("a used agent token was accepted")
	}
	ns.Close(hvaccess.CloseClientClosed)
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseClientClosed {
		t.Errorf("reason %q", got)
	}
	ns.Close(hvaccess.CloseClientClosed) // safe twice
	if _, err := res.c.Read(buf); err == nil {
		t.Error("the client's end stayed open after the session ended")
	}
}

// The agent token's 45 seconds count from the channel create: at 46 seconds it is refused.
func TestNativeAgentTokenExpires(t *testing.T) {
	e := newEnv(t)
	clk := e.withClock()
	in, hash := e.nativeIn(e.admin, hvaccess.KindConsole, e.host, e.vm, clk.now().Add(120*time.Second))
	r := e.nativeOpen(e.admin, in, hash)
	ns, err := e.redeem(r)
	if err != nil {
		t.Fatal(err)
	}
	old := agentStreamWait.Get()
	agentStreamWait.Set(2 * time.Second)
	t.Cleanup(func() { agentStreamWait.Set(old) })
	done := make(chan error, 1)
	go func() { _, err := ns.Attach(e.ctx, "", 0); done <- err }()
	var job startedJob
	for i := 0; i < 100 && job.action == ""; i++ {
		job, _ = e.jobs.last(hvaccess.ActionRelayOpen)
		time.Sleep(20 * time.Millisecond)
	}
	var rp relayParams
	_ = json.Unmarshal(job.params, &rp)
	clk.set(46 * time.Second)
	e.mu.Lock()
	e.device = e.host
	e.mu.Unlock()
	if _, resp, err := e.dialAgent(r.res.SessionID, rp.Token, true); err == nil {
		closeBody(resp)
		t.Error("an agent token 46 s after the channel create was accepted")
	}
	// Nothing came: the channel create gives up and the session ends as setup_timeout.
	if err := <-done; err == nil {
		t.Error("attach succeeded with no agent")
	}
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseSetupTimeout {
		t.Errorf("reason %q", got)
	}
}

// Rows: device RDP is a kind of its own: the job is remote.rdp_relay_open with a session ID, a stream path and a token only; the
// kind checks look at the device, not a VM, so it does not end as vm_moved at the first check.
func TestNativeDeviceRDP(t *testing.T) {
	e := newEnv(t)
	clk := e.withClock()
	dev := e.rdpDevice(e.org, e.site, "PC-1")
	// A device without the capability is refused at the download.
	plain := e.computer(e.org, e.site, "OLD-PC")
	e.exec(`UPDATE devices SET agent_accepts = '{}' WHERE id = $1`, plain)
	in, _ := e.nativeIn(e.admin, hvaccess.KindDeviceRDP, plain, "", clk.now().Add(120*time.Second))
	if _, err := e.svc.OpenNative(e.ctx, e.admin.caller, in); !isStatus(err, apperr.KindConflict, "agent_too_old") {
		t.Fatalf("a device without the capability: %v", err)
	}
	// Another organization's device is not found.
	other := e.rdpDevice(e.org2, e.siteO2, "FAR-PC")
	inO, _ := e.nativeIn(e.admin, hvaccess.KindDeviceRDP, other, "", clk.now().Add(120*time.Second))
	if _, err := e.svc.OpenNative(e.ctx, e.admin.caller, inO); !isStatus(err, apperr.KindNotFound, "") {
		t.Fatalf("a device of another organization: %v", err)
	}
	// A device RDP request with a VM or an address is refused.
	bad, _ := e.nativeIn(e.admin, hvaccess.KindDeviceRDP, dev, e.vm, clk.now().Add(120*time.Second))
	if _, err := e.svc.OpenNative(e.ctx, e.admin.caller, bad); !isStatus(err, apperr.KindInvalid, "") {
		t.Fatalf("a device request that names a VM: %v", err)
	}
	// The browser open takes no device RDP.
	if _, err := e.svc.Open(e.ctx, e.admin.caller, OpenInput{Host: dev, WebSession: e.admin.web, Kind: hvaccess.KindDeviceRDP}); !isStatus(err, apperr.KindInvalid, "") {
		t.Fatalf("the browser open of device RDP: %v", err)
	}
	in, hash := e.nativeIn(e.admin, hvaccess.KindDeviceRDP, dev, "", clk.now().Add(120*time.Second))
	r := e.nativeOpen(e.admin, in, hash)
	a := e.attach(r, dev)
	if a.job.action != hvaccess.ActionRemoteRDPRelayOpen {
		t.Errorf("job %s", a.job.action)
	}
	var keys map[string]json.RawMessage
	_ = json.Unmarshal(a.job.params, &keys)
	if len(keys) != 3 || keys["sessionId"] == nil || keys["streamUrl"] == nil || keys["token"] == nil {
		t.Errorf("the device job carries %v", keys)
	}
	// The first verdicts do not end it (the VM check would).
	l := e.svc.get(r.res.SessionID)
	clk.set(10 * time.Minute)
	if v := e.svc.verdict(l); v != "" {
		t.Fatalf("a healthy device session ended: %s", v)
	}
	if e.auditCount(hvaccess.AuditRemoteRDPNativeOpen) != 1 || e.auditCount(hvaccess.AuditRdgwTunnelOpen) != 1 {
		t.Error("the open is audited once: the device row and the tunnel")
	}
	// The agent loses the capability: the session ends.
	e.exec(`UPDATE devices SET agent_accepts = '{}' WHERE id = $1`, dev)
	if v := e.svc.verdict(l); v != hvaccess.CloseAgentLost {
		t.Errorf("capability gone: %q", v)
	}
	e.exec(`UPDATE devices SET agent_accepts = ARRAY[$2]::text[] WHERE id = $1`, dev, hvaccess.CapabilityRDPRelay)
	// The device moves to another organization.
	e.exec(`UPDATE devices SET organization_id = $2, site_id = $3 WHERE id = $1`, dev, e.org2, e.siteO2)
	if v := e.svc.verdict(l); v != hvaccess.CloseDeviceMoved {
		t.Errorf("device moved: %q", v)
	}
	e.svc.EndForDevices(e.ctx, []uuid.UUID{dev})
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseDeviceMoved {
		t.Errorf("a moved device closed its session as %q", got)
	}
	if e.auditCount(hvaccess.AuditRemoteRDPNativeClose) != 1 {
		t.Error("the close is audited under the device RDP name")
	}
}

// Rows: idle (not checked for native), kind checks for console and guest (the VM running and in the inventory), web session.
func TestNativeVerdicts(t *testing.T) {
	e := newEnv(t)
	clk := e.withClock()
	in, hash := e.nativeIn(e.admin, hvaccess.KindConsole, e.host, e.vm, clk.now().Add(120*time.Second))
	r := e.nativeOpen(e.admin, in, hash)
	a := e.attach(r, e.host)
	l := e.svc.get(r.res.SessionID)
	// Idle: the server does not check it for a native session. An hour without a byte is nothing; a browser session ends.
	clk.set(60 * time.Minute)
	e.exec(`UPDATE sessions SET idle_expires_at = now() - interval '1 hour' WHERE id = $1`, e.admin.web)
	if v := e.svc.verdict(l); v != "" {
		t.Fatalf("a quiet native session ended: %q (the console sign-in's idle expiry is not checked either)", v)
	}
	ob := e.open(e.admin, e.consoleIn(e.vm2, e.admin))
	lb := e.svc.get(ob.res.SessionID)
	clk.set(92 * time.Minute) // 32 minutes after the browser session's last input
	if v := e.svc.verdict(l); v != "" {
		t.Fatalf("a quiet native session ended later: %q", v)
	}
	if v := e.svc.verdict(lb); v != hvaccess.CloseIdle {
		t.Errorf("a quiet browser session: %q", v)
	}
	// Kind checks: the VM leaves the inventory, or stops.
	e.setState(e.vm, "off")
	if v := e.svc.verdict(l); v != hvaccess.CloseVMStopped {
		t.Errorf("stopped: %q", v)
	}
	e.setInventory(e.host, [3]string{e.vm2, "db-1", "running"})
	if v := e.svc.verdict(l); v != hvaccess.CloseVMMoved {
		t.Errorf("moved: %q", v)
	}
	e.setState("", "")
	// Web session: revoked, past its absolute expiry; and the user disabled.
	e.exec(`UPDATE sessions SET revoked_at = now() WHERE id = $1`, e.admin.web)
	if v := e.svc.verdict(l); v != hvaccess.CloseSessionRevoked {
		t.Errorf("revoked: %q", v)
	}
	e.exec(`UPDATE sessions SET revoked_at = NULL, expires_at = now() + interval '30 minutes' WHERE id = $1`, e.admin.web)
	clk.set(29 * time.Minute)
	if v := e.svc.verdict(l); v != "" {
		t.Errorf("before the absolute expiry: %q", v)
	}
	clk.set(31 * time.Minute)
	if v := e.svc.verdict(l); v != hvaccess.CloseSessionRevoked {
		t.Errorf("past the absolute expiry: %q", v)
	}
	clk.set(0)
	e.exec(`UPDATE users SET status = 'disabled' WHERE id = $1`, e.admin.id)
	if v := e.svc.verdict(l); v != hvaccess.CloseUserDisabled {
		t.Errorf("disabled: %q", v)
	}
	e.exec(`UPDATE users SET status = 'active' WHERE id = $1`, e.admin.id)
	// The hard maximum counts from the connect.
	clk.set(9 * time.Hour)
	e.exec(`UPDATE sessions SET expires_at = now() + interval '20 hours' WHERE id = $1`, e.admin.web)
	if v := e.svc.verdict(l); v != hvaccess.CloseHardTimeout {
		t.Errorf("hard maximum: %q", v)
	}
	_ = a
}

// Row: rights. Read again every 5 minutes (not before), for both fronts; a lost right ends the session as rights_removed.
func TestRightsAreRecheckedEveryFiveMinutes(t *testing.T) {
	e := newEnv(t)
	clk := e.withClock()
	dev := e.rdpDevice(e.org, e.site, "PC-2")
	in, hash := e.nativeIn(e.admin, hvaccess.KindDeviceRDP, dev, "", clk.now().Add(120*time.Second))
	r := e.nativeOpen(e.admin, in, hash)
	e.attach(r, dev)
	ln := e.svc.get(r.res.SessionID)
	ob := e.open(e.admin, e.consoleIn(e.vm, e.admin))
	lb := e.svc.get(ob.res.SessionID)
	// Browser sessions last 8 hours by default; keep the clock inside the idle window by touching the activity.
	keepAlive := func(now time.Duration) {
		clk.set(now)
		lb.activity.Store(clk.now().UnixNano())
	}
	// The admin loses the right (the lookup now builds a caller of another organization's administrator).
	e.mu.Lock()
	e.people[e.admin.id] = e.other.caller
	e.mu.Unlock()
	keepAlive(299 * time.Second)
	if v := e.svc.verdict(ln); v != "" {
		t.Errorf("native at 299 s: %q", v)
	}
	if v := e.svc.verdict(lb); v != "" {
		t.Errorf("browser at 299 s: %q", v)
	}
	keepAlive(301 * time.Second)
	if v := e.svc.verdict(ln); v != hvaccess.CloseRightsRemoved {
		t.Errorf("native at 301 s: %q", v)
	}
	if v := e.svc.verdict(lb); v != hvaccess.CloseRightsRemoved {
		t.Errorf("browser at 301 s: %q", v)
	}
	// A technician keeps remote desktop but loses the console right: a console ends, a device session does not.
	e.mu.Lock()
	e.people[e.admin.id] = e.tech.caller
	e.mu.Unlock()
	ln.lastRights.Store(0)
	lb.lastRights.Store(0)
	if v := e.svc.verdict(ln); v != "" {
		t.Errorf("a device session of a technician: %q", v)
	}
	if v := e.svc.verdict(lb); v != hvaccess.CloseRightsRemoved {
		t.Errorf("a console of a technician: %q", v)
	}
	// A person whose rights cannot be read keeps the session until the next check.
	e.mu.Lock()
	delete(e.people, e.admin.id)
	e.mu.Unlock()
	ln.lastRights.Store(0)
	if v := e.svc.verdict(ln); v != "" {
		t.Errorf("rights that cannot be read: %q", v)
	}
	// The same check runs through the session's own watch.
	old := nativeWatchEvery.Get()
	nativeWatchEvery.Set(50 * time.Millisecond)
	t.Cleanup(func() { nativeWatchEvery.Set(old) })
	e.mu.Lock()
	e.people[e.admin.id] = e.other.caller
	e.mu.Unlock()
	ln.lastRights.Store(0)
	ln.poke <- struct{}{}
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseRightsRemoved {
		t.Errorf("the watch ended it as %q", got)
	}
}

// A guest RDP session on a linked VM needs remote desktop on the linked computer too; losing it ends the session.
func TestRightsOnALinkedGuest(t *testing.T) {
	e := realEnv(t)
	clk := e.withClock()
	e.exec(`INSERT INTO hyperv_guests (host_device_id, vm_id, organization_id, site_id, guest_device_id, link_state) VALUES ($1, $2, $3, $4, $5, 'linked')`,
		e.host, e.vm3, e.org, e.site, e.guestDev)
	// A site administrator of the host's site, who also has the guest's site: the guest is on site2.
	sa := e.person("both@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: e.org, SiteID: e.site}, rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: e.org, SiteID: e.site2})
	in, hash := e.nativeIn(sa, hvaccess.KindGuestRDP, e.host, e.vm3, clk.now().Add(120*time.Second))
	in.Address = "10.77.0.31"
	r := e.nativeOpen(sa, in, hash)
	ns, err := e.redeem(r)
	if err != nil {
		t.Fatal(err)
	}
	_ = ns
	l := e.svc.get(r.res.SessionID)
	clk.set(6 * time.Minute)
	if v := e.svc.verdict(l); v != "" {
		t.Fatalf("a session with both rights: %q", v)
	}
	// The person keeps the host's site and loses the guest's.
	hostOnly := e.person("host-only@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: e.org, SiteID: e.site})
	e.mu.Lock()
	e.people[sa.id] = hostOnly.caller
	e.mu.Unlock()
	clk.set(12 * time.Minute)
	if v := e.svc.verdict(l); v != hvaccess.CloseRightsRemoved {
		t.Errorf("without the linked computer's site: %q", v)
	}
}

// Row: feature off. Turning rdgw.enabled or an organization's native switch off ends the open native sessions (within 30 s: the
// watch runs every 30), and not a browser session; a download is refused with the matching refusal.
func TestFeatureOffEndsNativeSessions(t *testing.T) {
	e := newEnv(t)
	clk := e.withClock()
	old := nativeWatchEvery.Get()
	nativeWatchEvery.Set(50 * time.Millisecond)
	t.Cleanup(func() { nativeWatchEvery.Set(old) })
	in, hash := e.nativeIn(e.admin, hvaccess.KindConsole, e.host, e.vm, clk.now().Add(120*time.Second))
	r := e.nativeOpen(e.admin, in, hash)
	e.attach(r, e.host)
	ob := e.open(e.admin, e.consoleIn(e.vm2, e.admin))
	lb := e.svc.get(ob.res.SessionID)
	lb.activity.Store(time.Now().Add(time.Hour).UnixNano())
	e.exec(`INSERT INTO settings (key, value, updated_at) VALUES ('rdgw.enabled', 'false', now())`)
	if v := e.svc.verdict(lb); v != "" {
		t.Errorf("a browser session ended for the native switch: %q", v)
	}
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseFeatureOff {
		t.Errorf("the platform switch ended it as %q", got)
	}
	in2, hash2 := e.nativeIn(e.admin, hvaccess.KindConsole, e.host, e.vm3, clk.now().Add(120*time.Second))
	_ = hash2
	if _, err := e.svc.OpenNative(e.ctx, e.admin.caller, in2); !isStatus(err, apperr.KindConflict, "gateway_off") {
		t.Errorf("a download with the gateway off: %v", err)
	}
	e.exec(`UPDATE settings SET value = 'true' WHERE key = 'rdgw.enabled'`)
	e.exec(`INSERT INTO rdp_org_settings (organization_id, native_enabled) VALUES ($1, false)`, e.org)
	if _, err := e.svc.OpenNative(e.ctx, e.admin.caller, in2); !isStatus(err, apperr.KindConflict, "native_off") {
		t.Errorf("a download with the organization's switch off: %v", err)
	}
	// An organization's switch also ends an open one.
	e.exec(`UPDATE rdp_org_settings SET native_enabled = true WHERE organization_id = $1`, e.org)
	in3, hash3 := e.nativeIn(e.admin, hvaccess.KindConsole, e.host, e.vm3, clk.now().Add(120*time.Second))
	r3 := e.nativeOpen(e.admin, in3, hash3)
	e.attach(r3, e.host)
	e.exec(`UPDATE rdp_org_settings SET native_enabled = false WHERE organization_id = $1`, e.org)
	if got := e.waitClosed(r3.res.SessionID); got != hvaccess.CloseFeatureOff {
		t.Errorf("the organization's switch ended it as %q", got)
	}
}

// Rows: client vanished, client not reading.
func TestNativeClientEnds(t *testing.T) {
	e := newEnv(t)
	clk := e.withClock()
	open := func(vm string) (*attached, nativeRow) {
		in, hash := e.nativeIn(e.admin, hvaccess.KindConsole, e.host, vm, clk.now().Add(120*time.Second))
		r := e.nativeOpen(e.admin, in, hash)
		return e.attach(r, e.host), r
	}
	// client_lost is the gateway's call (it sees the frames, keepalives included), told through Close.
	a, r := open(e.vm)
	a.ns.Close(hvaccess.CloseClientLost)
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseClientLost {
		t.Errorf("client lost: %q", got)
	}
	// A reason the contract does not list counts as client_closed.
	a, r = open(e.vm2)
	a.ns.Close("made_up_reason")
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseClientClosed {
		t.Errorf("an unknown reason: %q", got)
	}
	// The client's end closing without a word is client_closed.
	a, r = open(e.vm3)
	_ = a.conn.Close()
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseClientClosed {
		t.Errorf("the client closed: %q", got)
	}
	// A client that stops reading: the write to it passes its deadline, and the session ends as slow_viewer.
	old := nativeWriteWait.Get()
	nativeWriteWait.Set(150 * time.Millisecond)
	t.Cleanup(func() { nativeWriteWait.Set(old) })
	e.exec(`UPDATE hyperv_relay_sessions SET state = 'closed', closed_at = now(), close_reason = 'replaced' WHERE state <> 'closed'`)
	a, r = open(e.vm)
	a.agent.binary(t, []byte("nobody is reading this"))
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseSlowViewer {
		t.Errorf("a client that does not read: %q", got)
	}
	_, _ = io.Discard, a
}

// Row: host or device moved: every kind by host, a device RDP session by its device, and the sessions whose VM links a moved
// guest, on both fronts.
func TestMovedGuestEndsLinkedSessions(t *testing.T) {
	e := realEnv(t)
	clk := e.withClock()
	e.exec(`INSERT INTO hyperv_guests (host_device_id, vm_id, organization_id, site_id, guest_device_id, link_state) VALUES ($1, $2, $3, $4, $5, 'linked')`,
		e.host, e.vm3, e.org, e.site, e.guestDev)
	linkedBrowser := e.open(e.admin, e.consoleIn(e.vm3, e.admin))
	inN, hashN := e.nativeIn(e.admin, hvaccess.KindGuestRDP, e.host, e.vm3, clk.now().Add(120*time.Second))
	inN.Address = "10.77.0.32"
	linkedNative := e.nativeOpen(e.admin, inN, hashN)
	unlinked := e.open(e.admin, e.guestIn(e.vm2, e.admin, "10.77.0.33"))
	e.svc.EndForDevices(e.ctx, []uuid.UUID{e.guestDev})
	for name, id := range map[string]uuid.UUID{"browser console": linkedBrowser.res.SessionID, "native guest": linkedNative.res.SessionID} {
		if got := e.waitClosed(id); got != hvaccess.CloseDeviceMoved {
			t.Errorf("%s of a moved guest: %q", name, got)
		}
	}
	if st, _ := e.sessionRow(unlinked.res.SessionID); st == "closed" {
		t.Error("a session of a VM that is not linked to the moved guest ended")
	}
	// The host moving ends every kind by the host's ID: both fronts.
	inH, hashH := e.nativeIn(e.admin, hvaccess.KindConsole, e.host, e.vm, clk.now().Add(120*time.Second))
	hostNative := e.nativeOpen(e.admin, inH, hashH)
	e.svc.EndForDevices(e.ctx, []uuid.UUID{e.host})
	for _, id := range []uuid.UUID{hostNative.res.SessionID, unlinked.res.SessionID} {
		if got := e.waitClosed(id); got != hvaccess.CloseDeviceMoved {
			t.Errorf("a session of a moved host: %q", got)
		}
	}
}

// Row: the tunnel create's refusals after the redemption statement. Each closes the row with its reason and audits it.
func TestRedeemRefusals(t *testing.T) {
	e := newEnv(t)
	clk := e.withClock()
	dev := e.rdpDevice(e.org, e.site, "PC-3")
	fresh := func() nativeRow {
		in, hash := e.nativeIn(e.admin, hvaccess.KindDeviceRDP, dev, "", clk.now().Add(120*time.Second))
		return e.nativeOpen(e.admin, in, hash)
	}
	reset := func() {
		e.exec(`UPDATE users SET status = 'active'`)
		e.exec(`UPDATE sessions SET revoked_at = NULL, expires_at = now() + interval '8 hours'`)
		e.exec(`UPDATE devices SET organization_id = $2, site_id = $3, agent_accepts = ARRAY[$4]::text[] WHERE id = $1`, dev, e.org, e.site, hvaccess.CapabilityRDPRelay)
		e.exec(`DELETE FROM rdp_org_settings`)
		e.mu.Lock()
		e.people[e.admin.id] = e.admin.caller
		e.mu.Unlock()
	}
	for _, c := range []struct {
		name, denial, closed string
		act                  func()
	}{
		{"user disabled", "user_disabled", hvaccess.CloseUserDisabled, func() { e.exec(`UPDATE users SET status = 'disabled' WHERE id = $1`, e.admin.id) }},
		{"web session revoked", "session_revoked", hvaccess.CloseSessionRevoked, func() { e.exec(`UPDATE sessions SET revoked_at = now() WHERE id = $1`, e.admin.web) }},
		{"web session expired", "session_revoked", hvaccess.CloseSessionRevoked, func() {
			e.exec(`UPDATE sessions SET expires_at = now() - interval '1 minute' WHERE id = $1`, e.admin.web)
		}},
		{"rights removed", "rights_removed", hvaccess.CloseRightsRemoved, func() {
			e.mu.Lock()
			e.people[e.admin.id] = e.other.caller
			e.mu.Unlock()
		}},
		{"device moved", "device_moved", hvaccess.CloseDeviceMoved, func() {
			e.exec(`UPDATE devices SET organization_id = $2, site_id = $3 WHERE id = $1`, dev, e.org2, e.siteO2)
		}},
		{"capability missing", "capability_missing", hvaccess.CloseNotConnected, func() { e.exec(`UPDATE devices SET agent_accepts = '{}' WHERE id = $1`, dev) }},
		{"feature off", "feature_off", hvaccess.CloseFeatureOff, func() {
			e.exec(`INSERT INTO rdp_org_settings (organization_id, native_enabled) VALUES ($1, false)`, e.org)
		}},
		{"address mismatch when the organization asks", "address_mismatch", hvaccess.CloseNotConnected, func() {
			e.exec(`INSERT INTO rdp_org_settings (organization_id, native_same_address) VALUES ($1, true)`, e.org)
		}},
	} {
		reset()
		r := fresh()
		c.act()
		addr := netip.MustParseAddr("203.0.113.9")
		if c.denial == "address_mismatch" {
			addr = netip.MustParseAddr("198.51.100.7")
		}
		_, err := e.svc.RedeemNative(e.ctx, r.hash, addr, "PC")
		if !isDenied(err, c.denial) {
			t.Errorf("%s: %v", c.name, err)
			continue
		}
		if got := e.waitClosed(r.res.SessionID); got != c.closed {
			t.Errorf("%s: the row closed as %q, want %q", c.name, got, c.closed)
		}
	}
	if n := e.auditCount(hvaccess.AuditRdgwTunnelDenied); n != 8 {
		t.Errorf("%d tunnel_denied rows, want 8", n)
	}
	// A different address does not matter when the organization does not ask, and it is recorded.
	reset()
	r := fresh()
	if _, err := e.svc.RedeemNative(e.ctx, r.hash, netip.MustParseAddr("198.51.100.7"), "PC"); err != nil {
		t.Fatalf("a different address without the setting: %v", err)
	}
	var mismatch bool
	if err := e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT address_mismatch FROM hyperv_relay_sessions WHERE id = $1`, r.res.SessionID).Scan(&mismatch)
	}); err != nil || !mismatch {
		t.Errorf("the mismatch is recorded: %v %v", mismatch, err)
	}
}

// Rows: operator or manager End, server restart, agent lost, hard maximum: as today, and the same for a native session.
func TestNativeEndsAsToday(t *testing.T) {
	e := newEnv(t)
	clk := e.withClock()
	in, hash := e.nativeIn(e.admin, hvaccess.KindConsole, e.host, e.vm, clk.now().Add(120*time.Second))
	r := e.nativeOpen(e.admin, in, hash)
	a := e.attach(r, e.host)
	if err := e.svc.End(e.ctx, e.siteAdmin.caller, e.host, r.res.SessionID); err != nil {
		t.Fatalf("a manager's End: %v", err)
	}
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseManageEnded {
		t.Errorf("manager: %q", got)
	}
	a.agent.closed(t)
	in, hash = e.nativeIn(e.admin, hvaccess.KindConsole, e.host, e.vm2, clk.now().Add(120*time.Second))
	r = e.nativeOpen(e.admin, in, hash)
	e.attach(r, e.host)
	if err := e.svc.End(e.ctx, e.admin.caller, e.host, r.res.SessionID); err != nil {
		t.Fatal(err)
	}
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseOperatorEnded {
		t.Errorf("operator: %q", got)
	}
	// The agent stops answering.
	in, hash = e.nativeIn(e.admin, hvaccess.KindConsole, e.host, e.vm3, clk.now().Add(120*time.Second))
	r = e.nativeOpen(e.admin, in, hash)
	e.attach(r, e.host)
	e.exec(`UPDATE hyperv_relay_sessions SET last_ping_at = now() - interval '5 minutes' WHERE id = $1`, r.res.SessionID)
	if n, _ := e.svc.reapOrphans(e.ctx, false); n != 1 {
		t.Fatalf("reaped %d", n)
	}
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseAgentLost {
		t.Errorf("agent lost: %q", got)
	}
	// A redeemed row that never got its channel: 45 seconds after the redemption.
	in, hash = e.nativeIn(e.admin, hvaccess.KindConsole, e.host, e.vm, clk.now().Add(120*time.Second))
	r = e.nativeOpen(e.admin, in, hash)
	if _, err := e.redeem(r); err != nil {
		t.Fatal(err)
	}
	clk.set(46 * time.Second)
	if n, _ := e.svc.reapOrphans(e.ctx, false); n < 1 {
		t.Fatal("a redeemed row with no channel was not reaped")
	}
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseSetupTimeout {
		t.Errorf("no channel: %q", got)
	}
	// A server restart closes every open or pending row.
	in, hash = e.nativeIn(e.admin, hvaccess.KindConsole, e.host, e.vm2, clk.now().Add(120*time.Second))
	r = e.nativeOpen(e.admin, in, hash)
	if n, _ := e.svc.reapOrphans(e.ctx, true); n < 1 {
		t.Fatal("the restart reaped nothing")
	}
	if got := e.waitClosed(r.res.SessionID); got != hvaccess.CloseServerRestarted {
		t.Errorf("restart: %q", got)
	}
}

// A job that cannot be started, and an agent refusal, end the session with their reason; the result hook of either module
// reaches RelayOpenResult.
func TestNativeJobFailures(t *testing.T) {
	e := newEnv(t)
	clk := e.withClock()
	dev := e.rdpDevice(e.org, e.site, "PC-4")
	in, hash := e.nativeIn(e.admin, hvaccess.KindDeviceRDP, dev, "", clk.now().Add(120*time.Second))
	r := e.nativeOpen(e.admin, in, hash)
	ns, err := e.redeem(r)
	if err != nil {
		t.Fatal(err)
	}
	e.jobs.setErr(apperr.Conflict("agent_offline", "offline"))
	if _, err := ns.Attach(e.ctx, "", 0); err == nil {
		t.Error("attach with a failing job")
	}
	if got := e.waitClosed(r.res.SessionID); got != "agent_offline" {
		t.Errorf("reason %q", got)
	}
	e.jobs.setErr(nil)
	in, hash = e.nativeIn(e.admin, hvaccess.KindDeviceRDP, dev, "", clk.now().Add(120*time.Second))
	r = e.nativeOpen(e.admin, in, hash)
	ns, err = e.redeem(r)
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan error, 1)
	go func() { _, err := ns.Attach(e.ctx, "", 0); done <- err }()
	for i := 0; i < 100 && e.jobs.count() == 0; i++ {
		time.Sleep(20 * time.Millisecond)
	}
	// The device's agent answers the job with a refusal (Remote Desktop is off): the session ends with that code at once.
	e.svc.RelayOpenResult(e.ctx, r.res.SessionID, false, "rdp_off")
	if got := e.waitClosed(r.res.SessionID); got != "rdp_off" {
		t.Errorf("reason %q", got)
	}
	if err := <-done; err == nil {
		t.Error("attach returned a connection for a session that ended")
	}
	// Closing a pending session whose job was pushed asks the agent to stand down with the device's own action.
	if j, ok := e.jobs.last(hvaccess.ActionRemoteRDPRelayClose); !ok || j.device != dev {
		t.Errorf("no remote.rdp_relay_close for the device: %v", ok)
	}
}

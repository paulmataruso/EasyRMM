//go:build integration

// The native front end (ADR-0107): the download, the token, the broker, and every misuse of a token, each a refusal and a test.
//
//nolint:bodyclose
package relay

import (
	"context"
	"encoding/json"
	"errors"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	remotemod "github.com/paulmataruso/easyrmm/server/internal/winmod/remote"
)

// nativeJobs validates and records the device relay's jobs against the real catalog of the remote module, and hands the Hyper-V
// ones to the environment's own recorder.
type nativeJobs struct {
	inner *fakeJobs
	mu    sync.Mutex
	got   []startedJob
}

func (n *nativeJobs) Start(ctx context.Context, c access.Caller, device uuid.UUID, action string, params json.RawMessage) error {
	if !strings.Contains(action, ".") {
		return n.inner.Start(ctx, c, device, action, params)
	}
	cat, err := winmod.NewCatalog(remotemod.Actions()...)
	if err != nil {
		return err
	}
	a, ok := cat.Lookup(action)
	if !ok {
		return errors.New("no such action: " + action)
	}
	if _, err := a.Validate(params); err != nil {
		return err
	}
	n.mu.Lock()
	defer n.mu.Unlock()
	n.got = append(n.got, startedJob{c, device, action, params})
	return nil
}

func (n *nativeJobs) last(action string) (startedJob, bool) {
	n.mu.Lock()
	defer n.mu.Unlock()
	for i := len(n.got) - 1; i >= 0; i-- {
		if n.got[i].action == action {
			return n.got[i], true
		}
	}
	return startedJob{}, false
}

// principals is the rights the gateway rebuilds a person's access from; a test changes one to remove a right.
type principals struct {
	mu sync.Mutex
	m  map[uuid.UUID]*rbac.Principal
}

func (p *principals) LoadPrincipal(_ context.Context, id uuid.UUID) (*rbac.Principal, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if x, ok := p.m[id]; ok {
		return x, nil
	}
	return nil, errors.New("no such user")
}

// modGate says a module is off for an organization.
type modGate struct {
	mu  sync.Mutex
	off map[uuid.UUID]bool
}

func (g *modGate) Allowed(_ context.Context, org, _ uuid.UUID, _ modules.Module) bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	return !g.off[org] && devscope.Allowed(org)
}

type nenv struct {
	*env
	nj      *nativeJobs
	pr      *principals
	gate    *modGate
	gateway string
	refuse  string
	dev     uuid.UUID
	ip      netip.Addr
}

func newNative(t *testing.T) *nenv {
	t.Helper()
	e := newEnv(t)
	n := &nenv{env: e, nj: &nativeJobs{inner: e.jobs}, pr: &principals{m: map[uuid.UUID]*rbac.Principal{}}, gate: &modGate{off: map[uuid.UUID]bool{}},
		gateway: "rmm.example.org", ip: netip.MustParseAddr("203.0.113.9")}
	e.svc.jobs = n.nj
	for _, p := range []*person{e.admin, e.tech, e.siteAdmin, e.other} {
		n.pr.m[p.id] = p.caller.Principal
	}
	e.svc.WithNative(NativeConfig{Modules: n.gate, Principals: n.pr, ScopeOf: auth.DataScope, Gateway: func(context.Context) (string, string) { return n.gateway, n.refuse }})
	n.dev = n.newDevice(e.org, e.site, "PC-1")
	return n
}

// device is a Windows computer whose agent lists the device RDP capability.
func (n *nenv) newDevice(org, site uuid.UUID, name string) uuid.UUID {
	id := n.computer(org, site, name)
	n.exec(`UPDATE devices SET agent_accepts = agent_accepts || ARRAY[$2]::text[] WHERE id = $1`, id, hvaccess.CapabilityRDPRelay)
	return id
}

// fresh is an organization of its own with a computer and an administrator, so a test that changes the organization, the person
// or the computer changes nothing another test sees.
func (n *nenv) fresh(name string) (org, site, dev uuid.UUID, p *person) {
	n.t.Helper()
	org = n.id(`INSERT INTO organizations (name) VALUES ($1) RETURNING id`, name)
	site = n.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org)
	dev = n.newDevice(org, site, "pc-"+name)
	p = n.person(name+"@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: org})
	n.pr.m[p.id] = p.caller.Principal
	return
}

// resetLimit forgets the downloads counted so far, for a test that downloads more than a person would in a minute.
func (n *nenv) resetLimit() {
	n.svc.native.mu.Lock()
	clear(n.svc.native.mint)
	n.svc.native.mu.Unlock()
}

func (n *nenv) mintDevice(p *person, dev uuid.UUID) (*NativeResult, error) {
	return n.svc.OpenNative(n.ctx, p.caller, NativeInput{Host: dev, Kind: hvaccess.KindDeviceRDP, WebSession: p.web})
}

func (n *nenv) mustMint(p *person, dev uuid.UUID) *NativeResult {
	n.t.Helper()
	res, err := n.mintDevice(p, dev)
	if err != nil {
		n.t.Fatalf("download: %v", err)
	}
	return res
}

func (n *nenv) redeem(token string) (*NativeSession, error) {
	n.svc.native.armed.reset()
	return n.svc.Redeem(n.ctx, token, n.ip, "WIN-OP\x00\u202ePC")
}

// tokenOf reads the token from the file's gatewayaccesstoken line.
func tokenOf(t *testing.T, res *NativeResult) string {
	t.Helper()
	for _, l := range strings.Split(res.RDPFile, "\r\n") {
		if v, ok := strings.CutPrefix(l, "gatewayaccesstoken:s:"); ok {
			return v
		}
	}
	t.Fatal("the file has no token")
	return ""
}

func denial(t *testing.T, err error, want string) {
	t.Helper()
	var d *Denied
	if !errors.As(err, &d) || d.Reason != want {
		t.Fatalf("want a denial %q, got %v", want, err)
	}
}

func (n *nenv) count(action string) int {
	n.t.Helper()
	return len(n.auditDetails(action))
}

func (n *nenv) rowState(id uuid.UUID) (state, reason string) {
	n.t.Helper()
	var r *string
	if err := n.db.ReadTx(n.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(n.ctx, `SELECT state, close_reason FROM hyperv_relay_sessions WHERE id = $1`, id).Scan(&state, &r)
	}); err != nil {
		n.t.Fatal(err)
	}
	if r != nil {
		reason = *r
	}
	return
}

// The download: one row, one audit row, a token that is only a hash at rest, and a file that has everything and no password.
func TestNativeDownloadDevice(t *testing.T) {
	n := newNative(t)
	res := n.mustMint(n.admin, n.dev)
	token := tokenOf(t, res)
	if !validToken(token) || len(token) != hvaccess.TokenChars {
		t.Fatalf("token form %q", token)
	}
	if !strings.HasPrefix(res.Label, "pc-1-") || len(res.Label) != len("pc-1-")+8 || !strings.HasSuffix(res.FileName, ".rdp") || !strings.HasPrefix(res.FileName, res.Label) {
		t.Errorf("label %q file %q", res.Label, res.FileName)
	}
	for _, want := range []string{"full address:s:" + res.Label, "gatewayhostname:s:rmm.example.org", "authentication level:i:0", "autoreconnection enabled:i:0",
		"server port:i:3389", "redirectclipboard:i:0", "gatewaycredentialssource:i:5"} {
		if !strings.Contains(res.RDPFile, want+"\r\n") {
			t.Errorf("the file lacks %q:\n%s", want, res.RDPFile)
		}
	}
	if strings.Contains(strings.ToLower(res.RDPFile), "password") || strings.Contains(res.RDPFile, "username:") || strings.Contains(res.RDPFile, "pcb:") {
		t.Errorf("a device file carries no account and no pre-connection string:\n%s", res.RDPFile)
	}
	if d := time.Until(res.ExpiresAt); d < 100*time.Second || d > 125*time.Second {
		t.Errorf("the token lasts %v", d)
	}
	if res.EndsAt.Before(res.ExpiresAt) || len(res.Password) != 0 || res.Account != "" {
		t.Errorf("answer %+v", res)
	}
	// Only the hash is stored, and the token is in nothing else the server keeps.
	var stored []byte
	var front, state string
	var vm *string
	if err := n.db.ReadTx(n.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(n.ctx, `SELECT gateway_token_hash, front, state, vm_id FROM hyperv_relay_sessions WHERE id = $1`, res.SessionID).Scan(&stored, &front, &state, &vm)
	}); err != nil {
		t.Fatal(err)
	}
	if string(stored) != string(hashText(token)) || front != "native" || state != "pending" || vm != nil {
		t.Errorf("row: hash ok=%v front=%s state=%s vm=%v", string(stored) == string(hashText(token)), front, state, vm)
	}
	if all := n.everywhere(t, n.dev); strings.Contains(all, token) || strings.Contains(all, token[len(hvaccess.TokenPrefix):]) {
		t.Error("the token is in a log, an audit row, a row or a job")
	}
	if got := n.auditDetails(hvaccess.AuditRemoteRDPNativeOpen); len(got) != 1 || got[0]["front"] != "native" || got[0]["kind"] != hvaccess.KindDeviceRDP {
		t.Errorf("one open row, got %v", got)
	}
	if _, ok := n.nj.last(hvaccess.ActionRemoteRDPRelayOpen); ok {
		t.Error("the agent is told at channel create, not at the download")
	}
}

// Single use: a token redeems once; the second (and a concurrent one) is refused as used, with the session in the audit.
func TestNativeSingleUse(t *testing.T) {
	n := newNative(t)
	res := n.mustMint(n.admin, n.dev)
	token := tokenOf(t, res)
	ns, err := n.redeem(token)
	if err != nil {
		t.Fatal(err)
	}
	if ns.ID() != res.SessionID {
		t.Error("the redeemed session is not the downloaded one")
	}
	if got := n.auditDetails(hvaccess.AuditRdgwTunnelOpen); len(got) != 1 || got[0]["clientAddress"] != "203.0.113.9" || got[0]["clientName"] != "WIN-OPPC" {
		t.Errorf("the tunnel-open row (client name cleaned): %v", got)
	}
	if _, err := n.redeem(token); err == nil {
		t.Fatal("a token was used twice")
	} else {
		denial(t, err, "used")
	}
	if got := n.auditDetails(hvaccess.AuditRdgwTunnelDenied); len(got) != 1 || got[0]["sessionId"] != res.SessionID.String() || got[0]["reason"] != "used" {
		t.Errorf("the denial names the session and the reason: %v", got)
	}
	flags, idle, err := ns.Auth(n.ctx)
	if err != nil || flags != hvaccess.RedirDisableDrive|hvaccess.RedirDisablePrinter|hvaccess.RedirDisablePort|hvaccess.RedirDisablePnp|hvaccess.RedirDisableClipboard || idle != hvaccess.NativeLimitIdleTimeoutMinutes {
		t.Errorf("auth flags %#x idle %d err %v", flags, idle, err)
	}

	// Two tunnels at once with one token: exactly one wins.
	res2 := n.mustMint(n.admin, n.dev)
	tok2 := tokenOf(t, res2)
	var wg sync.WaitGroup
	wins := make(chan struct{}, 8)
	for range 8 {
		wg.Go(func() {
			if _, err := n.svc.Redeem(n.ctx, tok2, n.ip, "x"); err == nil {
				wins <- struct{}{}
			}
		})
	}
	wg.Wait()
	if len(wins) != 1 {
		t.Errorf("%d concurrent tunnels redeemed one token", len(wins))
	}
}

// The token itself: unknown, malformed, expired, and after its session ended.
func TestNativeTokenMisuse(t *testing.T) {
	n := newNative(t)
	good := tokenOf(t, n.mustMint(n.admin, n.dev))
	for _, tok := range map[string]string{
		"empty": "", "short": good[:20], "long": good + "A", "no prefix": "xxxxxx" + good[6:], "alphabet": good[:10] + "+" + good[11:], "nul": good[:10] + "\x00" + good[11:],
		"utf16 text": "e\x00r\x00g\x00w\x001\x00_\x00",
	} {
		_, err := n.redeem(tok)
		denial(t, err, "malformed")
	}
	if n.count(hvaccess.AuditRdgwTunnelDenied) != 0 || n.count(hvaccess.AuditRdgwUnknownToken) != 0 {
		t.Error("a malformed token costs no database work and writes no row")
	}
	// Unknown: well formed and made up. Many from one client are one aggregated audit row.
	for range 5 {
		tok, _, _ := newGatewayToken()
		_, err := n.redeem(tok)
		denial(t, err, "unknown")
	}
	if got := n.auditDetails(hvaccess.AuditRdgwUnknownToken); len(got) != 1 || got[0]["client"] != "203.0.113.9" {
		t.Errorf("one aggregated row per client key: %v", got)
	}
	n.svc.AuditLockout(n.ctx, KeyFor(n.ip), 10)
	if n.count(hvaccess.AuditRdgwLockout) != 1 {
		t.Error("a lockout is one row")
	}
	// Expired.
	res := n.mustMint(n.admin, n.dev)
	n.exec(`UPDATE hyperv_relay_sessions SET gateway_expires_at = now() - interval '1 second' WHERE id = $1`, res.SessionID)
	_, err := n.redeem(tokenOf(t, res))
	denial(t, err, "expired")
	if got := n.auditDetails(hvaccess.AuditRdgwTunnelDenied); len(got) != 1 || got[0]["reason"] != "expired" {
		t.Errorf("an expired token with a session is audited with it: %v", got)
	}
	// After its session ended (and after the server forgot it was used) the token matches nothing.
	res = n.mustMint(n.admin, n.dev)
	n.svc.endByID(n.ctx, res.SessionID, hvaccess.CloseOperatorEnded)
	_, err = n.redeem(tokenOf(t, res))
	denial(t, err, "unknown")
	if st, why := n.rowState(res.SessionID); st != "closed" || why != hvaccess.CloseOperatorEnded {
		t.Errorf("row %s %s", st, why)
	}
}

// The person and the target: each case downloads, changes one thing, and is refused at the tunnel with its reason, the session is
// closed, and the denial is audited with the session. Each case has an organization of its own.
func TestNativeRedeemRefusals(t *testing.T) {
	n := newNative(t)
	cases := []struct {
		name   string
		change func(org, site, dev uuid.UUID, p *person)
		want   string
		close  string
	}{
		{"a revoked web session", func(_, _, _ uuid.UUID, p *person) {
			n.exec(`UPDATE sessions SET revoked_at = now() WHERE id = $1`, p.web)
		}, "session_revoked", hvaccess.CloseSessionRevoked},
		{"a web session past its absolute expiry", func(_, _, _ uuid.UUID, p *person) {
			n.exec(`UPDATE sessions SET expires_at = now() - interval '1 minute' WHERE id = $1`, p.web)
		}, "session_revoked", hvaccess.CloseSessionRevoked},
		{"a disabled user", func(_, _, _ uuid.UUID, p *person) {
			n.exec(`UPDATE users SET status = 'disabled' WHERE id = $1`, p.id)
		}, "user_disabled", hvaccess.CloseUserDisabled},
		{"rights removed between the download and the use", func(org, site, _ uuid.UUID, p *person) {
			// The person is now a technician at another site of the organization: no remote desktop right here.
			other := n.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Elsewhere') RETURNING id`, org)
			pr, err := rbac.NewPrincipal(p.id, []rbac.Assignment{{Role: rbac.RoleTechnician, OrganizationID: org, SiteID: other}})
			if err != nil {
				t.Fatal(err)
			}
			n.pr.mu.Lock()
			n.pr.m[p.id] = pr
			n.pr.mu.Unlock()
		}, "rights_removed", hvaccess.CloseRightsRemoved},
		{"the user's role removed entirely", func(_, _, _ uuid.UUID, p *person) {
			n.pr.mu.Lock()
			delete(n.pr.m, p.id)
			n.pr.mu.Unlock()
		}, "rights_removed", hvaccess.CloseRightsRemoved},
		{"the device moved to another organization", func(_, _, dev uuid.UUID, _ *person) {
			n.exec(`UPDATE devices SET organization_id = $2, site_id = $3 WHERE id = $1`, dev, n.org2, n.siteO2)
		}, "device_moved", hvaccess.CloseDeviceMoved},
		{"the capability gone", func(_, _, dev uuid.UUID, _ *person) {
			n.exec(`UPDATE devices SET agent_accepts = '{}' WHERE id = $1`, dev)
		}, "capability_missing", "agent_too_old"},
		{"native_enabled turned off", func(org, _, _ uuid.UUID, _ *person) {
			n.exec(`INSERT INTO rdp_org_settings (organization_id, native_enabled) VALUES ($1, false)`, org)
		}, "feature_off", hvaccess.CloseFeatureOff},
		{"rdgw.enabled turned off", func(_, _, _ uuid.UUID, _ *person) {
			n.exec(`INSERT INTO settings (key, value) VALUES ('rdgw.enabled', 'false') ON CONFLICT (key) DO UPDATE SET value = 'false'`)
		}, "feature_off", ""},
	}
	for i, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			org, site, dev, p := n.fresh("refusal" + string(rune('a'+i)))
			res := n.mustMint(p, dev)
			token := tokenOf(t, res)
			c.change(org, site, dev, p)
			t.Cleanup(func() { n.exec(`DELETE FROM settings WHERE key = 'rdgw.enabled'`) })
			_, err := n.redeem(token)
			denial(t, err, c.want)
			if c.name == "rdgw.enabled turned off" {
				// The token is not spent by a gateway that is off, and the gateway is unarmed.
				if n.svc.Armed(KeyFor(n.ip)) {
					t.Error("armed with the gateway off")
				}
				return
			}
			if st, why := n.rowState(res.SessionID); st != "closed" || why != c.close {
				t.Errorf("row %s %q, want closed %q", st, why, c.close)
			}
			found := false
			for _, d := range n.auditDetails(hvaccess.AuditRdgwTunnelDenied) {
				found = found || d["sessionId"] == res.SessionID.String() && d["reason"] == c.want
			}
			if !found {
				t.Errorf("the denial is not audited with its session and reason")
			}
			// Spent: a second try is "used", and nothing was started on the device.
			if _, err := n.redeem(token); err == nil {
				t.Error("a refused token redeemed again")
			}
			if _, ok := n.nj.last(hvaccess.ActionRemoteRDPRelayOpen); ok {
				t.Error("the agent was told")
			}
		})
	}
}

// Arming: unarmed with no token outstanding; armed while one is; for an organization that asks for the same address, only for the
// download's key.
func TestNativeArming(t *testing.T) {
	n := newNative(t)
	key := KeyFor(n.ip)
	n.svc.native.armed.reset()
	if n.svc.Armed(key) {
		t.Fatal("armed with nothing outstanding")
	}
	res := n.mustMint(n.admin, n.dev)
	if !n.svc.Armed(key) || !n.svc.Armed(KeyFor(netip.MustParseAddr("198.51.100.1"))) {
		t.Error("a token is outstanding: any key may knock")
	}
	n.exec(`INSERT INTO rdp_org_settings (organization_id, native_same_address) VALUES ($1, true)`, n.org)
	n.svc.native.armed.reset()
	if !n.svc.Armed(key) || n.svc.Armed(KeyFor(netip.MustParseAddr("198.51.100.1"))) {
		t.Error("same-address organizations arm only their download's key")
	}
	if !n.svc.Armed(KeyFor(netip.MustParseAddr("203.0.113.9"))) {
		t.Error("the key is the address")
	}
	if KeyFor(netip.MustParseAddr("2001:db8:1:2:3:4:5:6")) != KeyFor(netip.MustParseAddr("2001:db8:1:2:ffff::1")) || KeyFor(netip.MustParseAddr("::ffff:192.0.2.1")) != "192.0.2.1" {
		t.Error("an IPv6 key is its /64; a mapped IPv4 address is its IPv4")
	}
	// Redeemed or expired: unarmed again.
	n.exec(`UPDATE hyperv_relay_sessions SET gateway_expires_at = now() - interval '1 second' WHERE id = $1`, res.SessionID)
	n.svc.native.armed.reset()
	if n.svc.Armed(key) {
		t.Error("armed by an expired token")
	}
}

// A different address: refused when the organization asks, recorded and shown when it does not.
func TestNativeSameAddress(t *testing.T) {
	n := newNative(t)
	res := n.mustMint(n.admin, n.dev)
	elsewhere := netip.MustParseAddr("198.51.100.77")
	ns, err := n.svc.Redeem(n.ctx, tokenOf(t, res), elsewhere, "mstsc")
	if err != nil {
		t.Fatalf("a different address is allowed by default: %v", err)
	}
	var mismatch bool
	var client *string
	_ = n.db.ReadTx(n.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(n.ctx, `SELECT address_mismatch, client_address FROM hyperv_relay_sessions WHERE id = $1`, ns.ID()).Scan(&mismatch, &client)
	})
	if !mismatch || client == nil || *client != "198.51.100.77" {
		t.Errorf("mismatch %v client %v", mismatch, client)
	}
	org, _, dev, p := n.fresh("sameaddr")
	n.exec(`INSERT INTO rdp_org_settings (organization_id, native_same_address) VALUES ($1, true)`, org)
	res = n.mustMint(p, dev)
	_, err = n.svc.Redeem(n.ctx, tokenOf(t, res), elsewhere, "mstsc")
	denial(t, err, "address_mismatch")
	if st, why := n.rowState(res.SessionID); st != "closed" || why != "address_mismatch" {
		t.Errorf("row %s %s", st, why)
	}
}

// The target comes from the token, never from the client: the channel's names and port are recorded and ignored, and a second
// channel is refused. The agent is told the session, the stream and its token, and nothing else.
func TestNativeAttachDevice(t *testing.T) {
	n := newNative(t)
	res := n.mustMint(n.admin, n.dev)
	ns, err := n.redeem(tokenOf(t, res))
	if err != nil {
		t.Fatal(err)
	}
	n.as(n.admin)
	n.mu.Lock()
	n.device = n.dev
	n.mu.Unlock()
	type result struct {
		c   Conn
		err error
	}
	got := make(chan result, 1)
	go func() {
		c, err := ns.Attach(n.ctx, "evil.example.com\u202e", 22)
		got <- result{c, err}
	}()
	var job startedJob
	for i := 0; i < 200; i++ {
		var ok bool
		if job, ok = n.nj.last(hvaccess.ActionRemoteRDPRelayOpen); ok {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if job.action == "" {
		t.Fatal("the agent was not told")
	}
	var params map[string]any
	_ = json.Unmarshal(job.params, &params)
	if len(params) != 3 || params["sessionId"] != res.SessionID.String() || params["streamUrl"] != agentStreamPath+res.SessionID.String() || params["token"] == "" {
		t.Errorf("the job carries the session, the stream and the token only: %v", params)
	}
	if job.device != n.dev || job.caller.Principal == nil || job.caller.Principal.UserID != n.admin.id {
		t.Error("the job is the operator's own, on the computer the token names")
	}
	if _, err := ns.Attach(n.ctx, "again", 3389); err == nil {
		t.Error("a second channel was attached")
	} else {
		denial(t, err, "protocol")
	}
	agent, resp, err := n.dialAgent(res.SessionID, params["token"].(string), true)
	closeBody(resp)
	if err != nil {
		t.Fatal(err)
	}
	agent.control(t, hvaccess.ControlFrame{T: hvaccess.ControlReady})
	r := <-got
	if r.err != nil {
		t.Fatal(r.err)
	}
	// The names are recorded, cleaned, and used for nothing.
	var name *string
	var port *int
	var state string
	_ = n.db.ReadTx(n.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(n.ctx, `SELECT requested_name, requested_port, state FROM hyperv_relay_sessions WHERE id = $1`, res.SessionID).Scan(&name, &port, &state)
	})
	if name == nil || *name != "evil.example.com" || port == nil || *port != 22 || state != "open" {
		t.Errorf("requested %v %v state %s", name, port, state)
	}
	// Bytes go both ways, whole.
	agent.binary(t, []byte{3, 0, 0, 11, 1, 2, 3, 4, 5, 6, 7})
	buf := make([]byte, 64)
	nr, err := r.c.Read(buf)
	if err != nil || nr != 11 || buf[0] != 3 {
		t.Fatalf("from the target: %d %v", nr, err)
	}
	if _, err := r.c.Write([]byte{3, 0, 0, 5, 9}); err != nil {
		t.Fatal(err)
	}
	for {
		f := agent.next(t)
		if f.typ == websocket.MessageBinary {
			if len(f.data) != 5 || f.data[4] != 9 {
				t.Errorf("to the target: %v", f.data)
			}
			break
		}
	}
	ns.Close(hvaccess.CloseClientClosed, 0, 0)
	ns.Close(hvaccess.CloseClientClosed, 0, 0) // safe twice
	if st, why := n.rowState(res.SessionID); st != "closed" || why != hvaccess.CloseClientClosed {
		t.Errorf("row %s %s", st, why)
	}
	if got := n.auditDetails(hvaccess.AuditRemoteRDPNativeClose); len(got) != 1 {
		t.Errorf("one close row, got %d", len(got))
	}
	// The agent's token window for a native row counts from channel create, and its job and stream belong to this session only.
	if _, _, err := n.dialAgent(res.SessionID, params["token"].(string), true); err == nil {
		t.Error("the agent's token was used twice")
	}
}

// Rights removed between the tunnel and the channel: the channel create refuses and starts nothing.
func TestNativeAttachRechecksRights(t *testing.T) {
	n := newNative(t)
	_, _, dev, p := n.fresh("attachrights")
	ns, err := n.redeem(tokenOf(t, n.mustMint(p, dev)))
	if err != nil {
		t.Fatal(err)
	}
	n.exec(`UPDATE devices SET agent_accepts = '{}' WHERE id = $1`, dev)
	_, err = ns.Attach(n.ctx, "x", 1)
	denial(t, err, "capability_missing")
	if _, ok := n.nj.last(hvaccess.ActionRemoteRDPRelayOpen); ok {
		t.Error("the agent was told")
	}
	if st, _ := n.rowState(ns.ID()); st != "closed" {
		t.Errorf("state %s", st)
	}
}

// The permission matrix (ADR-0107 section 12.1).
func TestNativePermissionMatrix(t *testing.T) {
	n := newNative(t)
	consoleIn := func(p *person) NativeInput {
		return NativeInput{Host: n.host, VMID: n.vm, WebSession: p.web, Kind: hvaccess.KindConsole}
	}
	// A technician has the remote desktop right and not the console right.
	if _, err := n.mintDevice(n.tech, n.dev); err != nil {
		t.Errorf("a technician's device remote desktop: %v", err)
	}
	if _, err := n.svc.OpenNative(n.ctx, n.tech.caller, consoleIn(n.tech)); !isStatus(err, apperr.KindForbidden, "") {
		t.Errorf("a technician's console: %v", err)
	}
	if n.count(hvaccess.AuditConsoleDenied) != 1 {
		t.Error("a refused console is audited")
	}
	// The console for an administrator.
	if res, err := n.svc.OpenNative(n.ctx, n.admin.caller, consoleIn(n.admin)); err != nil || !strings.Contains(res.RDPFile, "pcb:s:"+n.vm+"\r\n") ||
		!strings.Contains(res.RDPFile, "negotiate security layer:i:0\r\n") || !strings.Contains(res.RDPFile, "server port:i:2179\r\n") || res.Account != "" || strings.Contains(res.RDPFile, "username:") {
		t.Errorf("the console file: %v\n%+v", err, res)
	}
	// The Hyper-V module off for the organization: the device's remote desktop works, the console is not found.
	n.gate.mu.Lock()
	n.gate.off[n.org] = true
	n.gate.mu.Unlock()
	if _, err := n.mintDevice(n.admin, n.dev); err != nil {
		t.Errorf("the module is off, device remote desktop: %v", err)
	}
	if _, err := n.svc.OpenNative(n.ctx, n.admin.caller, consoleIn(n.admin)); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("the module is off, console: %v", err)
	}
	if _, err := n.svc.OpenNative(n.ctx, n.admin.caller, NativeInput{Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindGuestRDP, Address: "10.77.0.11"}); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("the module is off, guest RDP: %v", err)
	}
	n.gate.mu.Lock()
	delete(n.gate.off, n.org)
	n.gate.mu.Unlock()
	// Remote access (MeshCentral) is not a dependency: the service has no handle on it, so every path above ran without it.
	n.resetLimit()
	// An organization outside the development scope: not found, for both.
	restore := devscope.Set(n.org2)
	defer restore()
	if _, err := n.mintDevice(n.admin, n.dev); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("outside the dev scope, device: %v", err)
	}
	if _, err := n.svc.OpenNative(n.ctx, n.admin.caller, consoleIn(n.admin)); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("outside the dev scope, console: %v", err)
	}
	restore()
	// Everything the caller may not see is not found: another organization's computer, a made-up one.
	if _, err := n.mintDevice(n.other, n.dev); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("another organization's device: %v", err)
	}
	if _, err := n.mintDevice(n.admin, uuid.New()); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("no such device: %v", err)
	}
	// A person with no console sign-in (an API key has no web session) gets nothing.
	if _, err := n.svc.OpenNative(n.ctx, n.admin.caller, NativeInput{Host: n.dev, Kind: hvaccess.KindDeviceRDP}); !isStatus(err, apperr.KindForbidden, "") {
		t.Errorf("no web session: %v", err)
	}
	if _, err := n.svc.OpenNative(n.ctx, access.System("x"), NativeInput{Host: n.dev, Kind: hvaccess.KindDeviceRDP, WebSession: uuid.New()}); !isStatus(err, apperr.KindForbidden, "") {
		t.Errorf("the system: %v", err)
	}
	// A web session that is not the caller's own.
	if _, err := n.svc.OpenNative(n.ctx, n.admin.caller, NativeInput{Host: n.dev, Kind: hvaccess.KindDeviceRDP, WebSession: n.tech.web}); !isStatus(err, apperr.KindForbidden, "") {
		t.Errorf("another person's web session: %v", err)
	}
}

// The switches and the gateway's name each refuse the download, with their own code, audited.
func TestNativeSwitchesRefuse(t *testing.T) {
	n := newNative(t)
	n.refuse = "ip_only"
	_, err := n.mintDevice(n.admin, n.dev)
	if !isStatus(err, apperr.KindConflict, "ip_only") {
		t.Errorf("ip only: %v", err)
	}
	n.refuse, n.gateway = "", ""
	if _, err = n.mintDevice(n.admin, n.dev); !isStatus(err, apperr.KindConflict, "gateway_name_missing") {
		t.Errorf("no name: %v", err)
	}
	n.gateway = "rmm.example.org"
	n.exec(`INSERT INTO rdp_org_settings (organization_id, native_enabled) VALUES ($1, false)`, n.org)
	if _, err = n.mintDevice(n.admin, n.dev); !isStatus(err, apperr.KindConflict, "native_off") {
		t.Errorf("organization off: %v", err)
	}
	n.exec(`DELETE FROM rdp_org_settings WHERE organization_id = $1`, n.org)
	n.exec(`INSERT INTO settings (key, value) VALUES ('rdgw.enabled', 'false')`)
	if _, err = n.mintDevice(n.admin, n.dev); !isStatus(err, apperr.KindConflict, "gateway_off") {
		t.Errorf("gateway off: %v", err)
	}
	n.exec(`DELETE FROM settings WHERE key = 'rdgw.enabled'`)
	n.exec(`UPDATE devices SET agent_accepts = '{}' WHERE id = $1`, n.dev)
	if _, err = n.mintDevice(n.admin, n.dev); !isStatus(err, apperr.KindConflict, "agent_too_old") {
		t.Errorf("no capability: %v", err)
	}
	if got := n.auditDetails(hvaccess.AuditRemoteRDPNativeDenied); len(got) != 5 {
		t.Errorf("five refusals audited, got %d", len(got))
	}
	if got := n.auditDetails(hvaccess.AuditRemoteRDPNativeOpen); len(got) != 0 {
		t.Error("a refusal made a row")
	}
	// The question the dialog asks, answered without minting.
	av, err := n.svc.DeviceAvailability(n.ctx, n.admin.caller, n.dev)
	if err != nil || av.Available || av.Code != "agent_too_old" || av.Text == "" {
		t.Errorf("availability %+v %v", av, err)
	}
	n.exec(`UPDATE devices SET agent_accepts = ARRAY[$2]::text[] WHERE id = $1`, n.dev, hvaccess.CapabilityRDPRelay)
	if av, err = n.svc.DeviceAvailability(n.ctx, n.admin.caller, n.dev); err != nil || !av.Available {
		t.Errorf("availability %+v %v", av, err)
	}
	if av, _ = n.svc.DeviceAvailability(n.ctx, n.tech.caller, n.dev); !av.Available {
		t.Errorf("a technician may use it: %+v", av)
	}
	if _, err = n.svc.DeviceAvailability(n.ctx, n.other.caller, n.dev); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("another organization: %v", err)
	}
	n.refuse = "gateway_name_missing"
	if av, _ = n.svc.DeviceAvailability(n.ctx, n.admin.caller, n.dev); av.Available || av.Code != "gateway_name_missing" {
		t.Errorf("no name: %+v", av)
	}
}

// Rate limit: a person's downloads are bounded, and the refusal says when to try again.
func TestNativeMintRateLimit(t *testing.T) {
	n := newNative(t)
	_, _, dev, p := n.fresh("ratelimit")
	// Every session of the same computer counts against the per-host limit too, so end each one.
	for i := range mintBurst {
		res, err := n.mintDevice(p, dev)
		if err != nil {
			t.Fatalf("download %d: %v", i, err)
		}
		n.svc.endByID(n.ctx, res.SessionID, hvaccess.CloseOperatorEnded)
	}
	_, err := n.mintDevice(p, dev)
	var ae *apperr.Error
	if !errors.As(err, &ae) || ae.Kind != apperr.KindTooMany || ae.Code != "rate_limited" {
		t.Fatalf("the seventh download: %v", err)
	}
	// Another person is not held back by it.
	if _, err := n.mintDevice(n.admin, n.dev); err != nil {
		t.Errorf("another person: %v", err)
	}
}

// The session lists and ends: the owner, or someone who may configure the computer; anyone else is told nothing.
func TestNativeListAndEnd(t *testing.T) {
	n := newNative(t)
	res := n.mustMint(n.tech, n.dev)
	items, err := n.svc.ListDevice(n.ctx, n.tech.caller, n.dev, 10)
	if err != nil || len(items) != 1 || items[0].ID != res.SessionID || items[0].Front != "native" || items[0].VMID != "" || !items[0].Mine || items[0].EndsAt == nil {
		t.Fatalf("list %v %v", items, err)
	}
	if _, err := n.svc.ListDevice(n.ctx, n.other.caller, n.dev, 10); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("another organization lists: %v", err)
	}
	// Another technician of the site is not the owner and has no right to configure: not found.
	t2 := n.person("tech2@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: n.org, SiteID: n.site})
	if err := n.svc.EndDevice(n.ctx, t2.caller, res.SessionID); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("another technician ends: %v", err)
	}
	if err := n.svc.EndDevice(n.ctx, n.other.caller, res.SessionID); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("another organization ends: %v", err)
	}
	if err := n.svc.EndDevice(n.ctx, n.siteAdmin.caller, res.SessionID); err != nil {
		t.Fatalf("a manager ends: %v", err)
	}
	if st, why := n.rowState(res.SessionID); st != "closed" || why != hvaccess.CloseManageEnded {
		t.Errorf("row %s %s", st, why)
	}
	if err := n.svc.EndDevice(n.ctx, n.tech.caller, res.SessionID); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("a closed session: %v", err)
	}
	if err := n.svc.EndDevice(n.ctx, n.tech.caller, uuid.New()); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("no such session: %v", err)
	}
	if err := n.svc.EndDevice(n.ctx, access.System("x"), res.SessionID); !isStatus(err, apperr.KindForbidden, "") {
		t.Errorf("the system: %v", err)
	}
	// The owner ends their own.
	res = n.mustMint(n.tech, n.dev)
	if err := n.svc.EndDevice(n.ctx, n.tech.caller, res.SessionID); err != nil {
		t.Fatal(err)
	}
	if st, why := n.rowState(res.SessionID); st != "closed" || why != hvaccess.CloseOperatorEnded {
		t.Errorf("row %s %s", st, why)
	}
	if n.count(AuditNativeEnd) != 2 {
		t.Error("each end is audited")
	}
}

// The settings: the platform's and an organization's, who may change them, and what they do to arming.
func TestNativeSettings(t *testing.T) {
	n := newNative(t)
	st, err := n.svc.NativeSettings(n.ctx)
	if err != nil || !st.Enabled || st.TokenSeconds != 120 {
		t.Fatalf("defaults %+v %v", st, err)
	}
	global := n.person("root@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	if _, err := n.svc.SetNativeSettings(n.ctx, n.admin.caller, NativeSettings{Enabled: true, TokenSeconds: 60}); err == nil {
		t.Error("an organization administrator changed the platform's settings")
	}
	for _, bad := range []int{0, 29, 601} {
		if _, err := n.svc.SetNativeSettings(n.ctx, global.caller, NativeSettings{Enabled: true, TokenSeconds: bad}); !isStatus(err, apperr.KindInvalid, "") {
			t.Errorf("%d seconds: %v", bad, err)
		}
	}
	if _, err := n.svc.SetNativeSettings(n.ctx, global.caller, NativeSettings{Enabled: true, TokenSeconds: 45}); err != nil {
		t.Fatal(err)
	}
	res := n.mustMint(n.admin, n.dev)
	if d := time.Until(res.ExpiresAt); d > 50*time.Second {
		t.Errorf("the token lasts %v, not the 45 seconds set", d)
	}
	if _, err := n.svc.SetNativeSettings(n.ctx, global.caller, NativeSettings{Enabled: false, TokenSeconds: 45}); err != nil {
		t.Fatal(err)
	}
	if n.svc.Armed(KeyFor(n.ip)) {
		t.Error("armed with the gateway off")
	}
	if _, err := n.mintDevice(n.admin, n.dev); !isStatus(err, apperr.KindConflict, "gateway_off") {
		t.Errorf("gateway off: %v", err)
	}
	if n.count(AuditNativeSettingsChanged) != 2 {
		t.Error("each change is audited")
	}

	set, err := n.svc.OrgNativeFor(n.ctx, n.admin.caller, n.org)
	if err != nil || !set.Enabled || set.SameAddress || !set.ConsolePassword {
		t.Fatalf("org defaults %+v %v", set, err)
	}
	if _, err := n.svc.OrgNativeFor(n.ctx, n.other.caller, n.org); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("another organization reads: %v", err)
	}
	if err := n.svc.SetOrgNative(n.ctx, n.tech.caller, n.org, OrgNative{}); err == nil {
		t.Error("a technician changed the organization's settings")
	}
	if err := n.svc.SetOrgNative(n.ctx, n.other.caller, n.org, OrgNative{}); !isStatus(err, apperr.KindNotFound, "") {
		t.Errorf("another organization writes: %v", err)
	}
	if err := n.svc.SetOrgNative(n.ctx, n.admin.caller, n.org, OrgNative{Enabled: true, SameAddress: true}); err != nil {
		t.Fatal(err)
	}
	if set, _ = n.svc.OrgNative(n.ctx, n.org); !set.Enabled || !set.SameAddress || set.ConsolePassword {
		t.Errorf("org settings %+v", set)
	}
	if n.count(AuditNativeOrgSettingsChanged) != 1 {
		t.Error("the change is audited")
	}
}

// A console with a temporary account (A8): the agent makes the account at the download, its password comes back once, and the
// password is in nothing the server keeps. The channel create then finds the agent already attached.
func TestNativeConsoleTemporaryAccount(t *testing.T) {
	n := newNative(t)
	type out struct {
		res *NativeResult
		err error
	}
	got := make(chan out, 1)
	go func() {
		res, err := n.svc.OpenNative(n.ctx, n.admin.caller, NativeInput{Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindConsole, Temporary: true})
		got <- out{res, err}
	}()
	var job startedJob
	for i := 0; i < 200; i++ {
		var ok bool
		if job, ok = n.jobs.last(hvaccess.ActionRelayOpen); ok {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	var rp relayParams
	if err := json.Unmarshal(job.params, &rp); err != nil || !rp.TempAccount || rp.Kind != hvaccess.KindConsole || rp.HardSeconds != 8*3600 || rp.VMID != n.vm {
		t.Fatalf("job parameters %+v %v", rp, err)
	}
	n.as(n.admin)
	n.mu.Lock()
	n.device = n.host
	n.mu.Unlock()
	agent, resp, err := n.dialAgent(uuid.MustParse(rp.SessionID), rp.Token, true)
	closeBody(resp)
	if err != nil {
		t.Fatal(err)
	}
	agent.account(t, tmpUser, tmpPass)
	agent.control(t, hvaccess.ControlFrame{T: hvaccess.ControlReady})
	o := <-got
	if o.err != nil {
		t.Fatal(o.err)
	}
	res := o.res
	if res.Account != tmpUser || string(res.Password) != tmpPass || !strings.Contains(res.RDPFile, `username:s:HV-1\`+tmpUser+"\r\n") || strings.Contains(res.RDPFile, tmpPass) {
		t.Fatalf("account %q, file %q", res.Account, res.RDPFile)
	}
	body, err := res.Encode()
	var back map[string]any
	if err != nil || json.Unmarshal(body, &back) != nil || back["password"] != tmpPass || strings.Count(string(body), "kD3#vB7$xW2") != 1 {
		t.Fatalf("the answer carries the password once: %s %v", body, err)
	}
	// The password is returned once and kept nowhere: not in a log, a row, an audit row, a job, a list.
	copyOf := string(res.Password)
	res.Zero()
	if !allZero(res.Password) {
		t.Error("Zero left the password")
	}
	if all := n.everywhere(t, n.host); strings.Contains(all, copyOf) {
		t.Error("the password is in a log, a row, an audit row, a job or a list")
	}
	if strings.Contains(string(mustJSON(t, res)), tmpPass) {
		t.Error("a plain marshal of the answer wrote the password")
	}
	if got := n.auditDetails(hvaccess.AuditConsoleOpen); len(got) != 1 || got[0]["temporaryAccount"] != true || got[0]["front"] != "native" {
		t.Errorf("the open row: %v", got)
	}
	// The tunnel: no second job, the agent is already attached.
	ns, err := n.redeem(tokenOf(t, res))
	if err != nil {
		t.Fatal(err)
	}
	flags, _, _ := ns.Auth(n.ctx)
	if flags != 0x1f {
		t.Errorf("a console redirects nothing: %#x", flags)
	}
	c, err := ns.Attach(n.ctx, "console", 2179)
	if err != nil {
		t.Fatal(err)
	}
	if n.jobs.count() != 1 {
		t.Errorf("%d jobs: the agent was told twice", n.jobs.count())
	}
	_ = c.Close()
	ns.Close(hvaccess.CloseClientClosed, 0, 0)
}

func mustJSON(t *testing.T, v any) []byte {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// When the host cannot make the account, the answer is the refusal and the session is gone: the dialog offers a host account.
func TestNativeConsoleTemporaryAccountRefused(t *testing.T) {
	n := newNative(t)
	done := make(chan error, 1)
	go func() {
		_, err := n.svc.OpenNative(n.ctx, n.admin.caller, NativeInput{Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindConsole, Temporary: true})
		done <- err
	}()
	var job startedJob
	for i := 0; i < 200; i++ {
		var ok bool
		if job, ok = n.jobs.last(hvaccess.ActionRelayOpen); ok {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	var rp relayParams
	_ = json.Unmarshal(job.params, &rp)
	n.svc.RelayOpenResult(n.ctx, uuid.MustParse(rp.SessionID), false, "account_dc")
	if err := <-done; !isStatus(err, apperr.KindConflict, "account_dc") {
		t.Fatalf("answer: %v", err)
	}
	if st, why := n.rowState(uuid.MustParse(rp.SessionID)); st != "closed" || why != "account_dc" {
		t.Errorf("row %s %s", st, why)
	}
	// The organization may turn the temporary account off, and a guest RDP file never has one.
	n.exec(`INSERT INTO rdp_org_settings (organization_id, native_console_password) VALUES ($1, false)`, n.org)
	if _, err := n.svc.OpenNative(n.ctx, n.admin.caller, NativeInput{Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindConsole, Temporary: true}); !isStatus(err, apperr.KindInvalid, "") {
		t.Errorf("the organization turned it off: %v", err)
	}
	if _, err := n.svc.OpenNative(n.ctx, n.admin.caller, NativeInput{Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindGuestRDP, Address: "10.77.0.11", Temporary: true}); !isStatus(err, apperr.KindInvalid, "") {
		t.Errorf("guest with a temporary account: %v", err)
	}
}

// A guest RDP file: the target is the one the download chose, and the agent is told it whatever the client asks for.
func TestNativeGuestRDPTarget(t *testing.T) {
	n := newNative(t)
	res, err := n.svc.OpenNative(n.ctx, n.admin.caller, NativeInput{Host: n.host, VMID: n.vm2, WebSession: n.admin.web, Kind: hvaccess.KindGuestRDP, Address: "10.77.0.11"})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(res.RDPFile, "server port:i:3389\r\n") || strings.Contains(res.RDPFile, "pcb:") || strings.Contains(res.RDPFile, "10.77.0.11") {
		t.Errorf("the guest file shows the label, not the address:\n%s", res.RDPFile)
	}
	ns, err := n.redeem(tokenOf(t, res))
	if err != nil {
		t.Fatal(err)
	}
	n.as(n.admin)
	n.mu.Lock()
	n.device = n.host
	n.mu.Unlock()
	go func() { _, _ = ns.Attach(n.ctx, "169.254.169.254", 22) }()
	var job startedJob
	for i := 0; i < 200; i++ {
		var ok bool
		if job, ok = n.jobs.last(hvaccess.ActionRelayOpen); ok {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	var rp relayParams
	if err := json.Unmarshal(job.params, &rp); err != nil || rp.Address != "10.77.0.11" || rp.Port != 3389 || rp.VMID != n.vm2 || rp.Kind != hvaccess.KindGuestRDP {
		t.Errorf("the agent was told %+v %v, not what the client asked for", rp, err)
	}
	n.svc.endByID(n.ctx, res.SessionID, hvaccess.CloseOperatorEnded)
}

// A VM's second console takes over the first, as in an open, and a bad request is refused before anything is made.
func TestNativeConsoleTakeoverAndValidation(t *testing.T) {
	n := newNative(t)
	first, err := n.svc.OpenNative(n.ctx, n.admin.caller, NativeInput{Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindConsole})
	if err != nil {
		t.Fatal(err)
	}
	second, err := n.svc.OpenNative(n.ctx, n.siteAdmin.caller, NativeInput{Host: n.host, VMID: n.vm, WebSession: n.siteAdmin.web, Kind: hvaccess.KindConsole})
	if err != nil || len(second.TakesOver) != 1 || second.TakesOver[0] != "admin@example.com" {
		t.Fatalf("takeover %v %v", second, err)
	}
	if st, _ := n.rowState(first.SessionID); st != "pending" {
		t.Errorf("another person's console is not closed by a download: %s", st)
	}
	third, err := n.svc.OpenNative(n.ctx, n.admin.caller, NativeInput{Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindConsole})
	if err != nil {
		t.Fatal(err)
	}
	if st, why := n.rowState(first.SessionID); st != "closed" || why != hvaccess.CloseReplaced {
		t.Errorf("the same web session's earlier console is replaced: %s %s", st, why)
	}
	_ = third
	n.resetLimit()
	for name, in := range map[string]NativeInput{
		"no kind":       {Host: n.host, VMID: n.vm, WebSession: n.admin.web},
		"bad vm":        {Host: n.host, VMID: "x", WebSession: n.admin.web, Kind: hvaccess.KindConsole},
		"console addr":  {Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindConsole, Address: "10.1.1.1"},
		"guest no addr": {Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindGuestRDP},
		"guest loop":    {Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindGuestRDP, Address: "127.0.0.1"},
		"guest 2179":    {Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindGuestRDP, Address: "10.1.1.1", Port: 2179},
		"guest port":    {Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindGuestRDP, Address: "10.1.1.1", Port: 3390},
		"device vm":     {Host: n.dev, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindDeviceRDP},
		"device addr":   {Host: n.dev, WebSession: n.admin.web, Kind: hvaccess.KindDeviceRDP, Address: "10.1.1.1"},
	} {
		if _, err := n.svc.OpenNative(n.ctx, n.admin.caller, in); !isStatus(err, apperr.KindInvalid, "") {
			t.Errorf("%s: %v", name, err)
		}
	}
	n.resetLimit()
	if _, err := n.svc.OpenNative(n.ctx, n.admin.caller, NativeInput{Host: n.host, VMID: n.vmOff, WebSession: n.admin.web, Kind: hvaccess.KindConsole}); !isStatus(err, apperr.KindConflict, "vm_not_running") {
		t.Errorf("an off VM: %v", err)
	}
	if _, err := n.svc.OpenNative(n.ctx, n.admin.caller, NativeInput{Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindGuestRDP, Address: "10.1.1.1", Port: 3390, Confirm: "port:3390"}); err != nil {
		t.Errorf("a confirmed port: %v", err)
	}
}

// A VM linked to a computer: the tunnel checks the linked computer's rights too, and a linked computer that moved ends the use.
func TestNativeLinkedGuest(t *testing.T) {
	n := newNative(t)
	n.gst.mu.Lock()
	n.gst.links[n.vm] = n.guestDev
	n.gst.mu.Unlock()
	console := NativeInput{Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindConsole}
	res, err := n.svc.OpenNative(n.ctx, n.admin.caller, console)
	if err != nil {
		t.Fatal(err)
	}
	n.exec(`UPDATE devices SET organization_id = $2, site_id = $3 WHERE id = $1`, n.guestDev, n.org2, n.siteO2)
	_, err = n.redeem(tokenOf(t, res))
	denial(t, err, "device_moved")
	if st, why := n.rowState(res.SessionID); st != "closed" || why != hvaccess.CloseDeviceMoved {
		t.Errorf("row %s %s", st, why)
	}
	// The linked computer's right is the person's too: a technician of the host's site only has none at the guest's site.
	n.exec(`UPDATE devices SET organization_id = $2, site_id = $3 WHERE id = $1`, n.guestDev, n.org, n.site2)
	site, err := n.svc.OpenNative(n.ctx, n.siteAdmin.caller, console)
	if err == nil {
		t.Errorf("a site administrator without the linked computer's site opened its console: %v", site)
	}
	// The host's inventory no longer lists the VM: the computer the file named is gone.
	n.resetLimit()
	res, err = n.svc.OpenNative(n.ctx, n.admin.caller, console)
	if err != nil {
		t.Fatal(err)
	}
	n.setInventory(n.host)
	_, err = n.redeem(tokenOf(t, res))
	denial(t, err, "device_moved")
}

// A pending native row waits for its file: the browser's 30 seconds do not apply. It is reaped at the token's expiry plus 30 seconds
// with the reason not_connected.
func TestNativeReaper(t *testing.T) {
	n := newNative(t)
	res := n.mustMint(n.admin, n.dev)
	n.exec(`UPDATE hyperv_relay_sessions SET created_at = now() - interval '100 seconds' WHERE id = $1`, res.SessionID)
	if got, err := n.svc.reapOrphans(n.ctx, false); err != nil || got != 0 {
		t.Fatalf("reaped %d %v", got, err)
	}
	n.exec(`UPDATE hyperv_relay_sessions SET gateway_expires_at = now() - interval '31 seconds' WHERE id = $1`, res.SessionID)
	if got, err := n.svc.reapOrphans(n.ctx, false); err != nil || got != 1 {
		t.Fatalf("reaped %d %v", got, err)
	}
	if st, why := n.rowState(res.SessionID); st != "closed" || why != hvaccess.CloseNotConnected {
		t.Errorf("row %s %s", st, why)
	}
}

// The helpers that make the label and the file refuse what they must.
func TestNativeFileAndLabel(t *testing.T) {
	if got := Label("DC01.corp.example", "3FA2C1D0-aaaa-bbbb-cccc-dddddddddddd"); got != "dc01-corp-example-3fa2c1d0" {
		t.Errorf("label %q", got)
	}
	if got := Label("", "abc"); got != "computer-abc" {
		t.Errorf("label %q", got)
	}
	if got := Label(strings.Repeat("a", 100), "3fa2c1d0-0000"); len(got) != hvaccess.NativeLimitLabelMax || !strings.HasSuffix(got, "-3fa2c1d0") {
		t.Errorf("label %q", got)
	}
	// Two computers with one name in two organizations do not collide; a hostile name cannot break a line.
	a, b := Label("srv", uuid.NewString()), Label("srv", uuid.NewString())
	if a == b {
		t.Error("labels collide")
	}
	if got := Label("evil\r\nusername:s:x", "12345678"); strings.ContainsAny(got, "\r\n:") {
		t.Errorf("label %q", got)
	}
	tok, _, _ := newGatewayToken()
	in := FileInput{Kind: hvaccess.KindDeviceRDP, Label: "pc-12345678", Gateway: "rmm.example.org", Token: tok, Now: time.Date(2026, 12, 8, 14, 5, 0, 0, time.UTC)}
	name, body, err := DefaultFileBuilder(in)
	if err != nil || name != "pc-12345678-20261208-1405.rdp" || !strings.HasSuffix(string(body), "\r\n") {
		t.Fatalf("%q %v", name, err)
	}
	for what, bad := range map[string]FileInput{
		"label line break": {Kind: in.Kind, Label: "a\r\nb", Gateway: in.Gateway, Token: tok},
		"gateway nul":      {Kind: in.Kind, Label: in.Label, Gateway: "a\x00b", Token: tok},
		"gateway chars":    {Kind: in.Kind, Label: in.Label, Gateway: "a b;c", Token: tok},
		"bad token":        {Kind: in.Kind, Label: in.Label, Gateway: in.Gateway, Token: "ergw1_short"},
		"no label":         {Kind: in.Kind, Gateway: in.Gateway, Token: tok},
		"username break":   {Kind: in.Kind, Label: in.Label, Gateway: in.Gateway, Token: tok, Username: "a\nb"},
		"console no vm":    {Kind: hvaccess.KindConsole, Label: in.Label, Gateway: in.Gateway, Token: tok},
	} {
		if _, _, err := DefaultFileBuilder(bad); err == nil {
			t.Errorf("%s was accepted", what)
		}
	}
	if _, body, _ := DefaultFileBuilder(FileInput{Kind: hvaccess.KindGuestRDP, Label: in.Label, Gateway: "10.0.0.1", Token: tok, Clipboard: true}); !strings.Contains(string(body), "redirectclipboard:i:1\r\n") {
		t.Error("the clipboard follows the organization's choice for a guest")
	}
	if _, body, _ := DefaultFileBuilder(FileInput{Kind: hvaccess.KindConsole, Label: in.Label, Gateway: in.Gateway, Token: tok, Clipboard: true, VMID: uuid.NewString()}); !strings.Contains(string(body), "redirectclipboard:i:0\r\n") {
		t.Error("a console has no clipboard")
	}
	// The answer's JSON writer escapes what JSON needs.
	r := &NativeResult{Password: []byte("a\"b\\c<d\x01")}
	enc, err := r.Encode()
	var back map[string]any
	if err != nil || json.Unmarshal(enc, &back) != nil || back["password"] != "a\"b\\c<d\x01" {
		t.Errorf("encode %s %v", enc, err)
	}
}

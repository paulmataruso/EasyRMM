//go:build integration

// A WebSocket dial answers with a response whose body is already empty (the library closes the upgrade), so there is nothing to close.
//
//nolint:bodyclose
package relay

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/rdpcreds"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	hvmod "github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/access"
)

// fakeJobs records the jobs the relay starts.
type fakeJobs struct {
	mu     sync.Mutex
	starts []startedJob
	err    error
}

type startedJob struct {
	caller access.Caller
	device uuid.UUID
	action string
	params json.RawMessage
}

// Start checks the parameters against the real action schema, as jobs.RunWinmod does ("hyperv." + action), so no test opens
// a session with parameters the host's catalog would refuse (rc.30's relative stream path).
func (f *fakeJobs) Start(_ context.Context, c access.Caller, device uuid.UUID, action string, params json.RawMessage) error {
	if slices.Contains(hvaccess.DeviceRDPActions, action) {
		// The device RDP's own actions sit outside the Hyper-V catalog: the agent refuses anything but these keys.
		var m map[string]json.RawMessage
		if err := json.Unmarshal(params, &m); err != nil {
			return err
		}
		for k := range m {
			if k != "sessionId" && k != "streamUrl" && k != "token" {
				return errors.New("the device relay takes no " + k)
			}
		}
	} else {
		cat, err := winmod.NewCatalog(hvmod.Actions()...)
		if err != nil {
			return err
		}
		a, ok := cat.Lookup("hyperv." + action)
		if !ok {
			return errors.New("no such action: hyperv." + action)
		}
		if _, err := a.Validate(params); err != nil {
			return err
		}
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return f.err
	}
	f.starts = append(f.starts, startedJob{c, device, action, params})
	return nil
}

func (f *fakeJobs) last(action string) (startedJob, bool) {
	f.mu.Lock()
	defer f.mu.Unlock()
	for i := len(f.starts) - 1; i >= 0; i-- {
		if f.starts[i].action == action {
			return f.starts[i], true
		}
	}
	return startedJob{}, false
}

// relayParams is what relay_open carried.
type relayParams struct {
	SessionID string `json:"sessionId"`
	Kind      string `json:"kind"`
	VMID      string `json:"vmId"`
	Address   string `json:"address"`
	Port      int    `json:"port"`
	StreamURL string `json:"streamUrl"`
	Token     string `json:"token"`
	// TempAccount and HardSeconds ask the agent for a temporary console account.
	TempAccount bool `json:"tempAccount"`
	HardSeconds int  `json:"hardSeconds"`
}

// fakeCreds is the saved-credential opener.
type fakeCreds struct {
	mu   sync.Mutex
	uses []rdpcreds.HypervUse
	err  error

	chain    map[string][]rdpcreds.Candidate
	resolved []string
}

// Resolve is the automatic open's chooser: the candidates a test set for a device and purpose, else none.
func (f *fakeCreds) Resolve(_ context.Context, _ access.Caller, device uuid.UUID, purpose string) ([]rdpcreds.Candidate, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.resolved = append(f.resolved, device.String()+":"+purpose)
	return f.chain[device.String()+":"+purpose], nil
}

func (f *fakeCreds) setChain(device uuid.UUID, purpose string, c ...rdpcreds.Candidate) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.chain == nil {
		f.chain = map[string][]rdpcreds.Candidate{}
	}
	f.chain[device.String()+":"+purpose] = c
}

func (f *fakeCreds) OpenForHyperv(_ context.Context, u rdpcreds.HypervUse) (*rdpcreds.Opened, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.uses = append(f.uses, u)
	if f.err != nil {
		return nil, f.err
	}
	return &rdpcreds.Opened{Domain: "CORP", Username: "saved-admin", Password: []byte("saved-secret-pw")}, nil
}

// fakeGuests maps a VM to the guest device it is linked to.
type fakeGuests struct {
	mu    sync.Mutex
	links map[string]uuid.UUID
	err   error
}

func (f *fakeGuests) LinkedGuest(_ context.Context, _ uuid.UUID, vmID string) (uuid.UUID, bool, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return uuid.Nil, false, f.err
	}
	g, ok := f.links[vmID]
	return g, ok, nil
}

type person struct {
	id     uuid.UUID
	email  string
	web    uuid.UUID
	caller access.Caller
}

type env struct {
	// ownFacts says a test sets the host's console_info itself: guestIn then leaves it alone.
	ownFacts bool
	t        *testing.T
	ctx      context.Context
	db       *database.DB
	svc      *Service
	jobs     *fakeJobs
	creds    *fakeCreds
	gst      *fakeGuests
	guacd    *fakeGuacd
	logs     *syncBuffer
	srv      *httptest.Server

	org, org2           uuid.UUID
	site, site2, siteO2 uuid.UUID
	host, hostSite2     uuid.UUID
	otherHost, guestDev uuid.UUID
	vm, vm2, vm3        string
	vmOff, vmSaved      string

	admin, tech, siteAdmin, other *person

	// people maps a user to the caller the relay's rights re-check builds; a test replaces an entry to take rights away.
	people map[uuid.UUID]access.Caller

	// who the test routes act for.
	mu     sync.Mutex
	actor  *person
	device uuid.UUID
}

func (e *env) id(sql string, args ...any) uuid.UUID {
	e.t.Helper()
	var id uuid.UUID
	if err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(e.ctx, sql, args...).Scan(&id) }); err != nil {
		e.t.Fatal(err)
	}
	return id
}

func (e *env) exec(sql string, args ...any) {
	e.t.Helper()
	if err := e.db.InTx(e.ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(e.ctx, sql, args...); return err }); err != nil {
		e.t.Fatal(err)
	}
}

func (e *env) computer(org, site uuid.UUID, name string) uuid.UUID {
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return e.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_version, agent_accepts_build, agent_accepts)
		VALUES ($1, $2, $3, $3, 'windows', $4, now(), '1.0.0-rc.26', '1.0.0-rc.26', ARRAY[$5, $6]::text[]) RETURNING id`, org, site, name, key, hvaccess.CapabilityRelay, hvaccess.CapabilityConsoleAccount)
}

func (e *env) person(email string, assigns ...rbac.Assignment) *person {
	e.t.Helper()
	uid := e.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	tok := make([]byte, 32)
	_, _ = rand.Read(tok)
	web := e.id(`INSERT INTO sessions (token_hash, user_id, state, idle_expires_at, expires_at) VALUES ($1, $2, 'active', now() + interval '1 hour', now() + interval '8 hours') RETURNING id`, tok, uid)
	p, err := rbac.NewPrincipal(uid, assigns)
	if err != nil {
		e.t.Fatal(err)
	}
	actor := audit.Actor{Type: audit.ActorUser, ID: uid, Label: email, SourceIP: netip.MustParseAddr("203.0.113.9")}
	pp := &person{id: uid, email: email, web: web, caller: access.User(p, auth.DataScope(p), actor)}
	e.mu.Lock()
	e.people[uid] = pp.caller
	e.mu.Unlock()
	return pp
}

func guid() string { return uuid.NewString() }

func (e *env) setInventory(host uuid.UUID, vms ...[3]string) {
	e.t.Helper()
	type v struct {
		ID    string `json:"id"`
		Name  string `json:"name"`
		State string `json:"state"`
	}
	inv := struct {
		Total int `json:"total"`
		VMs   []v `json:"vms"`
	}{Total: len(vms)}
	for _, x := range vms {
		inv.VMs = append(inv.VMs, v{x[0], x[1], x[2]})
	}
	raw, _ := json.Marshal(inv)
	e.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, data) VALUES ($1, 'hyperv', 'hyperv.inventory', '', now(), $2)
		ON CONFLICT (device_id, action, params_hash) DO UPDATE SET data = EXCLUDED.data, taken_at = now()`, host, raw)
}

func (e *env) setState(vm, state string) {
	e.setInventory(e.host, [3]string{e.vm, "web-1", pick(vm == e.vm, state, "running")}, [3]string{e.vm2, "db-1", pick(vm == e.vm2, state, "running")},
		[3]string{e.vm3, "app-1", pick(vm == e.vm3, state, "running")}, [3]string{e.vmOff, "off-1", "off"}, [3]string{e.vmSaved, "saved-1", "saved"})
}

func pick(c bool, a, b string) string {
	if c {
		return a
	}
	return b
}

func newEnv(t *testing.T) *env {
	t.Helper()
	return newEnvWith(t, func(e *env) Guacd {
		return Guacd{Addr: e.guacd.addr(), Gateway: netip.MustParseAddr("127.0.0.1"), Peer: netip.MustParseAddr("127.0.0.1")}
	})
}

// newEnvWith builds the environment with the guacd the function names: the fake one above, or a real container
// (realguacd_integration_test.go).
func newEnvWith(t *testing.T, guacdOf func(*env) Guacd) *env {
	t.Helper()
	inst := testdb.New(t)
	e := &env{t: t, ctx: context.Background(), db: inst.DB, jobs: &fakeJobs{}, creds: &fakeCreds{}, gst: &fakeGuests{links: map[string]uuid.UUID{}},
		logs: &syncBuffer{}, guacd: newFakeGuacd(t), people: map[uuid.UUID]access.Caller{}}
	e.org = e.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	e.site = e.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, e.org)
	e.site2 = e.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, e.org)
	e.org2 = e.id(`INSERT INTO organizations (name) VALUES ('Other') RETURNING id`)
	e.siteO2 = e.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Far') RETURNING id`, e.org2)
	e.host = e.computer(e.org, e.site, "HV-1")
	e.hostSite2 = e.computer(e.org, e.site2, "HV-3")
	e.otherHost = e.computer(e.org2, e.siteO2, "HV-2")
	e.guestDev = e.computer(e.org, e.site2, "guest-1")
	e.vm, e.vm2, e.vm3, e.vmOff, e.vmSaved = guid(), guid(), guid(), guid(), guid()
	e.setState("", "")
	e.setInventory(e.otherHost, [3]string{e.vm, "web-1", "running"})
	e.admin = e.person("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.org})
	e.tech = e.person("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.org, SiteID: e.site})
	e.siteAdmin = e.person("siteadmin@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: e.org, SiteID: e.site})
	e.other = e.person("other@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.org2})
	e.actor, e.device = e.admin, e.host

	log := slog.New(slog.NewTextHandler(e.logs, &slog.HandlerOptions{Level: slog.LevelDebug}))
	svc, err := New(inst.DB, audit.New(inst.DB, time.Now), e.jobs, e.creds, e.gst, Config{Guacd: guacdOf(e), Caller: e.callerOf}, log)
	if err != nil {
		t.Fatal(err)
	}
	e.svc = svc
	mux := http.NewServeMux()
	mux.Handle("GET /stream/{id}", httpapi.Handle(func(w http.ResponseWriter, r *http.Request) error {
		id, _ := uuid.Parse(r.PathValue("id"))
		e.mu.Lock()
		a := e.actor
		e.mu.Unlock()
		return svc.Browser(w, r, a.caller, a.web, id, r.URL.Query().Get("ticket"))
	}))
	mux.Handle("GET /agent/{id}", httpapi.Handle(func(w http.ResponseWriter, r *http.Request) error {
		id, _ := uuid.Parse(r.PathValue("id"))
		e.mu.Lock()
		d := e.device
		e.mu.Unlock()
		return svc.Agent(w, r, d, id, r.Header.Get(hvaccess.AgentTokenHeader))
	}))
	e.srv = httptest.NewServer(httpapi.RequestContext(log)(mux))
	t.Cleanup(func() {
		e.srv.CloseClientConnections()
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		svc.Shutdown(ctx)
		e.srv.Close()
	})
	return e
}

// callerOf is the relay's rights lookup: the person's current caller.
func (e *env) callerOf(_ context.Context, user uuid.UUID) (access.Caller, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	c, ok := e.people[user]
	if !ok {
		return access.Caller{}, errors.New("no such user")
	}
	return c, nil
}

func (e *env) as(p *person) {
	e.mu.Lock()
	e.actor = p
	e.mu.Unlock()
}

// consoleIn is a console request with a typed account.
func (e *env) consoleIn(vm string, p *person) OpenInput {
	return OpenInput{Host: e.host, VMID: vm, WebSession: p.web, Kind: hvaccess.KindConsole,
		Credential: CredentialInput{Username: "hvadmin", Password: hvaccess.Secret("hunter2-console-pw")}, Size: Size{Width: 1280, Height: 720}}
}

// seedFacts stores the host's console_info the way a real read does, with addr among the VM's own addresses, so that an open of a guest
// address passes the server's check (which refuses when it has no facts). Facts a test set itself are left alone (ownFacts).
func (e *env) seedFacts(vm, addr string) {
	e.t.Helper()
	if e.ownFacts {
		return
	}
	key, err := consoleInfoKey(vm)
	if err != nil {
		e.t.Fatal(err)
	}
	e.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, data)
		VALUES ($1, 'hyperv', 'hyperv.console_info', $2, now(), jsonb_build_object('addresses', jsonb_build_array('172.16.0.85'), 'guestAddresses', jsonb_build_array($3::text)))
		ON CONFLICT (device_id, action, params_hash) DO UPDATE SET taken_at = now(),
			data = jsonb_set(windows_module_snapshots.data, '{guestAddresses}', windows_module_snapshots.data->'guestAddresses' || to_jsonb($3::text))`, e.host, key, addr)
}

func (e *env) guestIn(vm string, p *person, addr string) OpenInput {
	e.seedFacts(vm, addr)
	return OpenInput{Host: e.host, VMID: vm, WebSession: p.web, Kind: hvaccess.KindGuestRDP, Address: addr,
		Credential: CredentialInput{Username: "guestadmin", Domain: "CORP", Password: hvaccess.Secret("guest-typed-pw")}}
}

// opened is an open and the agent's token it produced.
type openedSession struct {
	res   *OpenResult
	token string
	p     relayParams
}

func (e *env) open(p *person, in OpenInput) *openedSession {
	e.t.Helper()
	res, err := e.svc.Open(e.ctx, p.caller, in)
	if err != nil {
		e.t.Fatalf("open: %v", err)
	}
	j, ok := e.jobs.last(hvaccess.ActionRelayOpen)
	if !ok {
		e.t.Fatal("no relay_open job")
	}
	var rp relayParams
	if err := json.Unmarshal(j.params, &rp); err != nil {
		e.t.Fatal(err)
	}
	return &openedSession{res: res, token: rp.Token, p: rp}
}

func (e *env) wsURL(path string) string { return "ws" + strings.TrimPrefix(e.srv.URL, "http") + path }

// fakeAgent is a host agent: it dials the agent stream, can say ready and answers pings.
type fakeAgent struct {
	ws     *websocket.Conn
	frames chan agentFrame
	cancel context.CancelFunc
	ctx    context.Context
}

type agentFrame struct {
	typ  websocket.MessageType
	data []byte
}

func (e *env) dialAgent(id uuid.UUID, token string, header bool) (*fakeAgent, *http.Response, error) {
	h := http.Header{}
	url := e.wsURL("/agent/" + id.String())
	if header {
		h.Set(hvaccess.AgentTokenHeader, token)
	} else {
		url += "?token=" + token
	}
	ctx, cancel := context.WithCancel(context.Background())
	ws, resp, err := websocket.Dial(ctx, url, &websocket.DialOptions{Subprotocols: []string{hvaccess.SubprotocolAgent}, HTTPHeader: h})
	if err != nil {
		cancel()
		return nil, resp, err
	}
	a := &fakeAgent{ws: ws, frames: make(chan agentFrame, 64), cancel: cancel, ctx: ctx}
	go func() {
		for {
			typ, data, err := ws.Read(ctx)
			if err != nil {
				close(a.frames)
				return
			}
			a.frames <- agentFrame{typ, data}
		}
	}()
	e.t.Cleanup(func() { cancel(); _ = ws.CloseNow() })
	return a, resp, nil
}

func (a *fakeAgent) control(t *testing.T, f hvaccess.ControlFrame) {
	t.Helper()
	b, _ := json.Marshal(f)
	if err := a.ws.Write(a.ctx, websocket.MessageText, b); err != nil {
		t.Fatal(err)
	}
}

func (a *fakeAgent) binary(t *testing.T, b []byte) {
	t.Helper()
	if err := a.ws.Write(a.ctx, websocket.MessageBinary, b); err != nil {
		t.Fatal(err)
	}
}

// next reads the next frame, failing on a close.
func (a *fakeAgent) next(t *testing.T) agentFrame {
	t.Helper()
	select {
	case f, ok := <-a.frames:
		if !ok {
			t.Fatal("the agent stream closed")
		}
		return f
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for the agent stream")
		return agentFrame{}
	}
}

// nextData reads frames until a binary data frame arrives, answering any keepalive ping that comes first.
// The server pings the agent as soon as the stream starts, which races the first data byte from guacd, so a
// caller that wants the data must be able to step past that ping. Ponging it keeps the session alive (an
// unanswered ping can trip the watchdog under the short keepalive timings), so this skips to the data without
// changing what the session sees.
func (a *fakeAgent) nextData(t *testing.T) agentFrame {
	t.Helper()
	for {
		f := a.next(t)
		if f.typ == websocket.MessageBinary {
			return f
		}
		var cf hvaccess.ControlFrame
		if json.Unmarshal(f.data, &cf) == nil && cf.T == hvaccess.ControlPing {
			a.control(t, hvaccess.ControlFrame{T: hvaccess.ControlPong})
			continue
		}
		t.Fatalf("agent got a text frame before any data: %q", f.data)
		return agentFrame{}
	}
}

// closed waits for the stream to end and returns the close code.
func (a *fakeAgent) closed(t *testing.T) {
	t.Helper()
	deadline := time.After(5 * time.Second)
	for {
		select {
		case _, ok := <-a.frames:
			if !ok {
				return
			}
		case <-deadline:
			t.Fatal("the agent stream did not close")
		}
	}
}

// fakeBrowser is the viewer: it dials the stream with a ticket and the page's origin.
type fakeBrowser struct {
	ws     *websocket.Conn
	ctx    context.Context
	frames chan string
	closed chan websocket.StatusCode
	reason chan string
}

func (e *env) dialBrowser(id uuid.UUID, ticket, origin string) (*fakeBrowser, *http.Response, error) {
	h := http.Header{}
	if origin != "" {
		h.Set("Origin", origin)
	}
	ctx, cancel := context.WithCancel(context.Background())
	ws, resp, err := websocket.Dial(ctx, e.wsURL("/stream/"+id.String()+"?ticket="+ticket), &websocket.DialOptions{Subprotocols: []string{hvaccess.SubprotocolBrowser}, HTTPHeader: h})
	if err != nil {
		cancel()
		return nil, resp, err
	}
	b := &fakeBrowser{ws: ws, ctx: ctx, frames: make(chan string, 256), closed: make(chan websocket.StatusCode, 1), reason: make(chan string, 1)}
	go func() {
		for {
			_, data, err := ws.Read(ctx)
			if err != nil {
				// The reason first: closeCode reads it without waiting once it has the code.
				var ce websocket.CloseError
				if errors.As(err, &ce) {
					b.reason <- ce.Reason
				}
				b.closed <- websocket.CloseStatus(err)
				close(b.frames)
				return
			}
			b.frames <- string(data)
		}
	}()
	e.t.Cleanup(func() { cancel(); _ = ws.CloseNow() })
	return b, resp, nil
}

func (b *fakeBrowser) send(t *testing.T, msg []byte) {
	t.Helper()
	if err := b.ws.Write(b.ctx, websocket.MessageText, msg); err != nil {
		t.Fatal(err)
	}
}

func (b *fakeBrowser) next(t *testing.T) string {
	t.Helper()
	select {
	case f, ok := <-b.frames:
		if !ok {
			t.Fatal("the viewer stream closed")
		}
		return f
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for the viewer stream")
		return ""
	}
}

// waitFrame reads until a frame contains want.
func (b *fakeBrowser) waitFrame(t *testing.T, want string) string {
	t.Helper()
	for {
		f := b.next(t)
		if strings.Contains(f, want) {
			return f
		}
	}
}

func (b *fakeBrowser) closeCode(t *testing.T) (websocket.StatusCode, string) {
	t.Helper()
	select {
	case c := <-b.closed:
		r := ""
		select {
		case r = <-b.reason:
		default:
		}
		return c, r
	case <-time.After(5 * time.Second):
		t.Fatal("the viewer stream did not close")
		return 0, ""
	}
}

// connect runs a whole session up to open: the agent dials in and says ready, the viewer connects with its ticket. It
// returns both ends.
func (e *env) connect(p *person, o *openedSession) (*fakeBrowser, *fakeAgent) {
	e.t.Helper()
	id := o.res.SessionID
	ag, resp, err := e.dialAgent(id, o.token, true)
	closeBody(resp)
	if err != nil {
		e.t.Fatalf("agent: %v", err)
	}
	ag.control(e.t, hvaccess.ControlFrame{T: hvaccess.ControlReady})
	e.as(p)
	br, resp, err := e.dialBrowser(id, o.res.Ticket, e.srv.URL)
	closeBody(resp)
	if err != nil {
		e.t.Fatalf("browser: %v", err)
	}
	first := br.next(e.t)
	if !strings.HasPrefix(first, "0.,36."+id.String()) {
		e.t.Fatalf("the tunnel's first message: %q", first)
	}
	return br, ag
}

func (e *env) sessionRow(id uuid.UUID) (state string, reason *string) {
	e.t.Helper()
	if err := e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT state, close_reason FROM hyperv_relay_sessions WHERE id = $1`, id).Scan(&state, &reason)
	}); err != nil {
		e.t.Fatal(err)
	}
	return
}

// waitClosed waits for the row to be closed and returns its reason.
func (e *env) waitClosed(id uuid.UUID) string {
	e.t.Helper()
	for i := 0; i < 100; i++ {
		if st, r := e.sessionRow(id); st == "closed" && r != nil {
			return *r
		}
		time.Sleep(50 * time.Millisecond)
	}
	e.t.Fatal("the session did not close")
	return ""
}

func (e *env) auditCount(action string) int {
	e.t.Helper()
	var n int
	if err := e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(e.ctx, `SELECT count(*) FROM audit_log WHERE action = $1`, action).Scan(&n)
	}); err != nil {
		e.t.Fatal(err)
	}
	return n
}

// closeBody closes the response a WebSocket dial returns (it has no body to read once the upgrade is done).
func closeBody(r *http.Response) {
	if r != nil && r.Body != nil {
		_ = r.Body.Close()
	}
}

var _ = io.Discard

func rbacSuper() rbac.Assignment { return rbac.Assignment{Role: rbac.RoleSuperAdmin} }

func rbacSiteAdmin(org, site uuid.UUID) rbac.Assignment {
	return rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: org, SiteID: site}
}

func (s *Service) liveCount() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return len(s.live)
}

// syncBuffer is a log buffer the server's goroutines write and a test reads.
type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

func (f *fakeJobs) count() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.starts)
}

// countAction counts the started jobs of one action. A test that asserts "no job was started" names the action it means: an earlier
// session of the same test ends on its own clock and may send its relay_close at any moment.
func (f *fakeJobs) countAction(action string) int {
	f.mu.Lock()
	defer f.mu.Unlock()
	n := 0
	for _, s := range f.starts {
		if s.action == action {
			n++
		}
	}
	return n
}

func (f *fakeJobs) setErr(err error) {
	f.mu.Lock()
	f.err = err
	f.mu.Unlock()
}

func (f *fakeCreds) all() []rdpcreds.HypervUse {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]rdpcreds.HypervUse(nil), f.uses...)
}

func (f *fakeCreds) setErr(err error) {
	f.mu.Lock()
	f.err = err
	f.mu.Unlock()
}

func (f *fakeGuests) setErr(err error) {
	f.mu.Lock()
	f.err = err
	f.mu.Unlock()
}

func (f *fakeGuests) link(vm string, guest uuid.UUID) {
	f.mu.Lock()
	f.links[vm] = guest
	f.mu.Unlock()
}

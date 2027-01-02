//go:build integration

package app_test

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"net/http"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
)

// Quick Assist over HTTP (ADR-0080): the restricted mode, step-up for what
// needs it, the public page, and the console's requests and acceptance.
func TestHTTPQuickAssist(t *testing.T) {
	h := newHarness(t, false)
	admin, secret := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	base := "/api/v1/organizations/" + acme + "/quickassist"

	var made struct {
		Token string `json:"token"`
		Path  string `json:"path"`
		Link  struct {
			ID   string `json:"id"`
			Test bool   `json:"test"`
		} `json:"link"`
	}
	admin.expect(http.StatusCreated, "POST", base+"/links", map[string]any{"kind": "one_time", "name": "Support for Acme"}, &made)
	if !made.Link.Test || !strings.HasPrefix(made.Token, "qal_") || made.Path != "/qa/"+made.Token {
		t.Fatalf("link: %+v", made)
	}
	var links struct {
		Links []map[string]any `json:"links"`
	}
	r := admin.expect(http.StatusOK, "GET", base+"/links", nil, &links)
	if len(links.Links) != 1 || strings.Contains(string(r.body), made.Token) {
		t.Fatalf("the list must not show the token: %s", r.body)
	}

	// A permanent link needs a second factor, and in the restricted mode is
	// refused even with one.
	wantStatus(t, admin.do("POST", base+"/links", map[string]any{"kind": "permanent"}), http.StatusUnauthorized, "step_up_required")
	wantStatus(t, admin.do("PUT", "/api/v1/quickassist/settings", map[string]string{"mode": "open"}), http.StatusUnauthorized, "step_up_required")
	admin.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, secret, time.Now().Add(30*time.Second))}, nil)
	wantStatus(t, admin.do("POST", base+"/links", map[string]any{"kind": "permanent"}), http.StatusConflict, "test_links_only")
	wantStatus(t, admin.do("POST", base+"/links", map[string]any{"kind": "bogus"}), http.StatusUnprocessableEntity, "")
	var mode struct {
		Mode string `json:"mode"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/quickassist/settings", nil, &mode)
	if mode.Mode != "own_test" {
		t.Fatalf("default mode %q", mode.Mode)
	}
	wantStatus(t, admin.do("PUT", "/api/v1/quickassist/settings", map[string]string{"mode": "x"}), http.StatusUnprocessableEntity, "")
	admin.expect(http.StatusOK, "PUT", "/api/v1/quickassist/settings", map[string]string{"mode": "open"}, nil)

	// The app-wide default lifetime of a new one-time link: set, read back,
	// and refused outside its bounds or when it is not JSON.
	admin.expect(http.StatusOK, "PUT", "/api/v1/quickassist/settings/default-life", map[string]int{"minutes": 90}, nil)
	var life struct {
		DefaultLifeMinutes int `json:"defaultLifeMinutes"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/quickassist/settings", nil, &life)
	if life.DefaultLifeMinutes != 90 {
		t.Fatalf("default life %d, want 90", life.DefaultLifeMinutes)
	}
	wantStatus(t, admin.do("PUT", "/api/v1/quickassist/settings/default-life", map[string]int{"minutes": 0}), http.StatusUnprocessableEntity, "")
	wantStatus(t, admin.do("PUT", "/api/v1/quickassist/settings/default-life", map[string]int{"minutes": 7*24*60 + 1}), http.StatusUnprocessableEntity, "")
	wantStatus(t, admin.do("PUT", "/api/v1/quickassist/settings/default-life", "ninety"), http.StatusBadRequest, "")
	var perm struct {
		Link struct {
			ID string `json:"id"`
		} `json:"link"`
		Token string `json:"token"`
	}
	admin.expect(http.StatusCreated, "POST", base+"/links", map[string]any{"kind": "permanent", "name": "Help desk"}, &perm)
	admin.expect(http.StatusOK, "POST", "/api/v1/quickassist/links/"+perm.Link.ID+"/pause", map[string]bool{"paused": true}, nil)
	admin.expect(http.StatusOK, "POST", "/api/v1/quickassist/links/"+perm.Link.ID+"/pause", map[string]bool{"paused": false}, nil)
	admin.expect(http.StatusOK, "POST", "/api/v1/quickassist/links/"+perm.Link.ID+"/revoke", nil, nil)
	wantStatus(t, admin.do("POST", "/api/v1/quickassist/links/nope/revoke", nil), http.StatusNotFound, "")
	wantStatus(t, admin.do("POST", "/api/v1/quickassist/links/nope/pause", map[string]bool{"paused": true}), http.StatusNotFound, "")
	wantStatus(t, admin.do("POST", "/api/v1/quickassist/links/"+perm.Link.ID+"/pause", "yes"), http.StatusBadRequest, "")
	wantStatus(t, admin.do("POST", "/api/v1/quickassist/sessions/"+uuid.NewString()+"/install", nil), http.StatusNotFound, "")
	wantStatus(t, admin.do("POST", "/api/v1/quickassist/sessions/nope/install", nil), http.StatusNotFound, "")

	// The public page: no session needed, locked-down headers, and one answer
	// for every link that cannot be used.
	anon := h.client()
	page := anon.do("GET", made.Path, nil)
	if page.status != http.StatusOK || !strings.Contains(string(page.body), "Support from") || !strings.Contains(string(page.body), "Acme") {
		t.Fatalf("page: %d %s", page.status, page.body)
	}
	if csp := page.header.Get("Content-Security-Policy"); !strings.Contains(csp, "frame-ancestors 'none'") || page.header.Get("Referrer-Policy") != "no-referrer" {
		t.Errorf("headers: %q %q", csp, page.header.Get("Referrer-Policy"))
	}
	missing := anon.do("GET", "/qa/qal_"+strings.Repeat("A", 43), nil)
	revoked := anon.do("GET", "/qa/"+perm.Token, nil)
	if missing.status != http.StatusNotFound || revoked.status != http.StatusNotFound || string(missing.body) != string(revoked.body) {
		t.Fatalf("an oracle between a missing and a revoked link: %d %d", missing.status, revoked.status)
	}
	// No builds are served here, so there is nothing to download.
	wantStatus(t, anon.do("GET", made.Path+"/download?os=linux", nil), http.StatusNotFound, "")
	wantStatus(t, anon.do("GET", made.Path+"/download?os=plan9", nil), http.StatusBadRequest, "")

	// A session, as the runner's request makes it, then the console's view.
	tr, _, err := h.deps.QuickAssist.Download(context.Background(), netip.MustParseAddr("192.0.2.10"), made.Token)
	if err != nil {
		t.Fatal(err)
	}
	pub, _, _ := ed25519.GenerateKey(rand.Reader)
	res, err := h.deps.QuickAssist.Enroll(context.Background(), netip.MustParseAddr("192.0.2.10"), quickassist.EnrollRequest{
		Ticket: base64.StdEncoding.EncodeToString(tr), PublicKey: base64.StdEncoding.EncodeToString(pub), Code: "424242", Consent: true,
		Facts: quickassist.Facts{Hostname: "front-desk", Platform: "linux", Elevated: true},
	})
	if err != nil {
		t.Fatal(err)
	}
	var waiting struct {
		Waiting int `json:"waiting"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/quickassist/waiting", nil, &waiting)
	if waiting.Waiting != 1 {
		t.Fatalf("waiting %d", waiting.Waiting)
	}
	var sessions struct {
		Sessions []map[string]any `json:"sessions"`
	}
	r = admin.expect(http.StatusOK, "GET", base+"/sessions", nil, &sessions)
	if len(sessions.Sessions) != 1 || strings.Contains(string(r.body), "424242") {
		t.Fatalf("sessions: %s", r.body)
	}
	wantStatus(t, admin.do("GET", base+"/sessions?state=bogus", nil), http.StatusBadRequest, "")
	sid := res.SessionID
	// The console's push channel: a signed-in browser opens it, and a change
	// of the organization's sessions arrives on it at once.
	wsCtx, wsCancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer wsCancel()
	wsURL := strings.Replace(h.srv.URL, "http", "ws", 1) + base + "/stream"
	if err := dialErr(wsCtx, wsURL, &websocket.DialOptions{HTTPClient: h.client().http, Host: "rmm.test", HTTPHeader: http.Header{"Origin": {publicOrigin}}}); err == nil {
		t.Fatal("the stream opened without a session")
	}
	ws, wsResp, err := websocket.Dial(wsCtx, wsURL, &websocket.DialOptions{HTTPClient: admin.http, Host: "rmm.test", HTTPHeader: http.Header{"Origin": {publicOrigin}}})
	closeBody(wsResp)
	if err != nil {
		t.Fatalf("stream: %v", err)
	}
	defer func() { _ = ws.CloseNow() }()
	if err := dialErr(wsCtx, wsURL, &websocket.DialOptions{HTTPClient: admin.http, Host: "rmm.test", HTTPHeader: http.Header{"Origin": {"https://evil.test"}}}); err == nil {
		t.Fatal("the stream opened for another origin")
	}
	wantStreamState := func(want string) {
		t.Helper()
		_, msg, err := ws.Read(wsCtx)
		if err != nil || !strings.Contains(string(msg), `"state":"`+want+`"`) || !strings.Contains(string(msg), sid) {
			t.Fatalf("stream message: %s %v (want %s)", msg, err, want)
		}
	}
	wantStatus(t, admin.do("POST", "/api/v1/quickassist/sessions/"+sid+"/accept", map[string]string{"code": "000000"}), http.StatusUnprocessableEntity, "wrong_code")
	admin.expect(http.StatusOK, "POST", "/api/v1/quickassist/sessions/"+sid+"/accept", map[string]string{"code": "424242"}, nil)
	wantStreamState("active")
	admin.expect(http.StatusOK, "GET", "/api/v1/quickassist/waiting", nil, &waiting)
	if waiting.Waiting != 0 {
		t.Fatalf("waiting after accept: %d", waiting.Waiting)
	}
	admin.expect(http.StatusNoContent, "POST", "/api/v1/quickassist/sessions/"+sid+"/takeover", nil, nil)
	admin.expect(http.StatusNoContent, "POST", "/api/v1/quickassist/sessions/"+sid+"/end", nil, nil)
	wantStreamState("active") // the takeover
	wantStreamState("ended")
	wantStatus(t, admin.do("POST", "/api/v1/quickassist/sessions/"+sid+"/end", nil), http.StatusConflict, "")
	wantStatus(t, admin.do("POST", "/api/v1/quickassist/sessions/"+sid+"/decline", nil), http.StatusConflict, "")
}

// The Instant Support portal over HTTP (ADR-0144): the settings, and the public
// landing page that is closed until an administrator turns it on. Public-page
// requests belong to no organization.
func TestHTTPInstantSupportPortal(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	anon := h.client()

	// Off by default: the public page says support is not available, there is no
	// logo, and the settings report it off with the /support address.
	off := anon.do("GET", "/support", nil)
	if off.status != http.StatusNotFound || !strings.Contains(string(off.body), "not available") {
		t.Fatalf("support off: %d %s", off.status, off.body)
	}
	wantStatus(t, anon.do("GET", "/support/logo", nil), http.StatusNotFound, "")
	var got struct {
		Enabled bool   `json:"enabled"`
		URL     string `json:"url"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/support-portal/settings", nil, &got)
	if got.Enabled || !strings.HasSuffix(got.URL, "/support") {
		t.Fatalf("settings off: %+v", got)
	}

	// Turn it on (no organization to choose; requests belong to none).
	wantStatus(t, admin.do("PUT", "/api/v1/support-portal/settings", "not json"), http.StatusBadRequest, "")
	var set struct {
		Enabled  bool   `json:"enabled"`
		Headline string `json:"headline"`
	}
	admin.expect(http.StatusOK, "PUT", "/api/v1/support-portal/settings", map[string]any{
		"enabled": true, "headline": "Get help now", "message": "We are here for you.",
	}, &set)
	if !set.Enabled || set.Headline != "Get help now" {
		t.Fatalf("set result: %+v", set)
	}

	// The public page now opens, with the headline and its own CSP that allows
	// the logo and the form's POST and nothing else.
	page := anon.do("GET", "/support", nil)
	if page.status != http.StatusOK || !strings.Contains(string(page.body), "Get help now") {
		t.Fatalf("support page: %d %s", page.status, page.body)
	}
	if csp := page.header.Get("Content-Security-Policy"); !strings.Contains(csp, "form-action 'self'") || !strings.Contains(csp, "img-src 'self'") {
		t.Errorf("portal CSP: %q", csp)
	}

	// The org-less Requests queue is reachable; it is empty here.
	var reqs struct {
		Sessions []map[string]any `json:"sessions"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/quickassist/requests", nil, &reqs)
	if len(reqs.Sessions) != 0 {
		t.Fatalf("requests: %v", reqs.Sessions)
	}

	// Start reaches the runner lookup; this harness serves no runner build, so
	// there is nothing to hand out.
	wantStatus(t, anon.do("POST", "/support/start", map[string]any{"name": "Jane", "os": "windows"}), http.StatusNotFound, "")
}

// dialErr dials and gives back only the error, closing the handshake response's body.
func dialErr(ctx context.Context, url string, o *websocket.DialOptions) error {
	c, resp, err := websocket.Dial(ctx, url, o)
	if resp != nil && resp.Body != nil {
		_ = resp.Body.Close()
	}
	if c != nil {
		_ = c.CloseNow()
	}
	return err
}

// closeBody closes a handshake response's body.
func closeBody(r *http.Response) {
	if r != nil && r.Body != nil {
		_ = r.Body.Close()
	}
}

// The remote engines over HTTP (ADR-0095): the platform and organization
// defaults, a link's choice, and the Direct screen's WebSocket with the same
// session, origin and subprotocol rules as the console's other streams.
func TestHTTPQuickAssistEngines(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	base := "/api/v1/organizations/" + acme + "/quickassist"

	var settings struct {
		EngineDefaults struct{ Windows, Linux string } `json:"engineDefaults"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/quickassist/settings", nil, &settings)
	if settings.EngineDefaults.Windows != "meshagent" || settings.EngineDefaults.Linux != "meshagent" {
		t.Fatalf("shipped defaults %+v", settings.EngineDefaults)
	}
	wantStatus(t, admin.do("PUT", "/api/v1/quickassist/settings", map[string]any{"engineDefaults": map[string]string{"linux": "direct"}}), http.StatusUnprocessableEntity, "")
	wantStatus(t, admin.do("PUT", "/api/v1/quickassist/settings", map[string]any{"engineDefaults": map[string]string{"windows": "bogus"}}), http.StatusUnprocessableEntity, "")
	admin.expect(http.StatusOK, "PUT", "/api/v1/quickassist/settings", map[string]any{"engineDefaults": map[string]string{"windows": "direct"}}, &settings)
	if settings.EngineDefaults.Windows != "direct" {
		t.Fatalf("after the change %+v", settings.EngineDefaults)
	}

	var org struct {
		Engine string `json:"engine"`
	}
	admin.expect(http.StatusOK, "GET", base+"/engine", nil, &org)
	if org.Engine != "" {
		t.Fatalf("org engine %q", org.Engine)
	}
	admin.expect(http.StatusOK, "PUT", base+"/engine", map[string]string{"engine": "meshagent"}, nil)
	admin.expect(http.StatusOK, "GET", base+"/engine", nil, &org)
	if org.Engine != "meshagent" {
		t.Fatalf("org engine %q", org.Engine)
	}
	wantStatus(t, admin.do("PUT", base+"/engine", map[string]string{"engine": "bogus"}), http.StatusUnprocessableEntity, "")
	admin.expect(http.StatusOK, "PUT", base+"/engine", map[string]string{"engine": ""}, nil)

	// A link names its engine; an unknown one is refused.
	wantStatus(t, admin.do("POST", base+"/links", map[string]any{"kind": "one_time", "engine": "bogus"}), http.StatusUnprocessableEntity, "")
	var made struct {
		Token string `json:"token"`
		Link  struct {
			Engine *string `json:"engine"`
		} `json:"link"`
	}
	admin.expect(http.StatusCreated, "POST", base+"/links", map[string]any{"kind": "one_time", "engine": "direct"}, &made)
	if made.Link.Engine == nil || *made.Link.Engine != "direct" {
		t.Fatalf("link %+v", made.Link)
	}

	// A Windows computer on that link gets a Direct session; the screen opens
	// only for who holds it, from the console's own origin, with the subprotocol.
	enroll := func(token, code string) string {
		tr, _, err := h.deps.QuickAssist.Download(context.Background(), netip.MustParseAddr("192.0.2.10"), token)
		if err != nil {
			t.Fatal(err)
		}
		pub, _, _ := ed25519.GenerateKey(rand.Reader)
		res, err := h.deps.QuickAssist.Enroll(context.Background(), netip.MustParseAddr("192.0.2.10"), quickassist.EnrollRequest{
			Ticket: base64.StdEncoding.EncodeToString(tr), PublicKey: base64.StdEncoding.EncodeToString(pub), Code: code, Consent: true,
			Facts: quickassist.Facts{Hostname: "front-desk", Platform: "windows"},
		})
		if err != nil {
			t.Fatal(err)
		}
		return res.SessionID
	}
	sid := enroll(made.Token, "424242")
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	wsURL := strings.Replace(h.srv.URL, "http", "ws", 1) + "/api/v1/quickassist/sessions/" + sid + "/direct"
	dial := func(c *client, origin string, sub ...string) (*websocket.Conn, *http.Response, error) {
		return websocket.Dial(ctx, wsURL, &websocket.DialOptions{HTTPClient: c.http, Host: "rmm.test", HTTPHeader: http.Header{"Origin": {origin}}, Subprotocols: sub})
	}
	// Before the accept there is no screen.
	if _, resp, err := dial(admin, publicOrigin, "easyrmm-qa-direct.v1"); err == nil || resp == nil || resp.StatusCode != http.StatusConflict {
		t.Fatalf("a screen before the accept: %v", err)
	} else {
		_ = resp.Body.Close()
	}
	admin.expect(http.StatusOK, "POST", "/api/v1/quickassist/sessions/"+sid+"/accept", map[string]string{"code": "424242"}, nil)
	if err := dialErr2(dial(h.client(), publicOrigin, "easyrmm-qa-direct.v1")); err == nil {
		t.Fatal("the screen opened without a session")
	}
	if err := dialErr2(dial(admin, "https://evil.test", "easyrmm-qa-direct.v1")); err == nil {
		t.Fatal("the screen opened for another origin")
	}
	// Without the subprotocol the connection is cut at once.
	bare, bareResp, err := dial(admin, publicOrigin)
	if bareResp != nil && bareResp.Body != nil {
		_ = bareResp.Body.Close()
	}
	if err != nil {
		t.Fatalf("dial without the subprotocol: %v", err)
	}
	if _, _, err := bare.Read(ctx); websocket.CloseStatus(err) != websocket.StatusPolicyViolation {
		t.Fatalf("an end without the subprotocol was served: %v", err)
	}
	ws, wsResp, err := dial(admin, publicOrigin, "easyrmm-qa-direct.v1")
	if wsResp != nil && wsResp.Body != nil {
		_ = wsResp.Body.Close()
	}
	if err != nil {
		t.Fatalf("the screen: %v", err)
	}
	if ws.Subprotocol() != "easyrmm-qa-direct.v1" {
		t.Fatalf("subprotocol %q", ws.Subprotocol())
	}
	// Ending the session closes it.
	admin.expect(http.StatusNoContent, "POST", "/api/v1/quickassist/sessions/"+sid+"/end", nil, nil)
	if _, _, err := ws.Read(ctx); websocket.CloseStatus(err) != websocket.StatusNormalClosure {
		t.Fatalf("the screen stayed open after the end: %v", err)
	}

	// A MeshAgent session has no screen of this kind.
	admin.expect(http.StatusOK, "PUT", base+"/engine", map[string]string{"engine": "meshagent"}, nil)
	var plain struct {
		Token string `json:"token"`
	}
	admin.expect(http.StatusCreated, "POST", base+"/links", map[string]any{"kind": "one_time"}, &plain)
	mid := enroll(plain.Token, "515151")
	admin.expect(http.StatusOK, "POST", "/api/v1/quickassist/sessions/"+mid+"/accept", map[string]string{"code": "515151"}, nil)
	wsURL = strings.Replace(h.srv.URL, "http", "ws", 1) + "/api/v1/quickassist/sessions/" + mid + "/direct"
	if _, resp, err := dial(admin, publicOrigin, "easyrmm-qa-direct.v1"); err == nil || resp == nil || resp.StatusCode != http.StatusConflict {
		t.Fatalf("a MeshAgent session's screen: %v", err)
	} else {
		_ = resp.Body.Close()
	}
}

// dialErr2 gives back only the error of a dial, closing what it opened.
func dialErr2(c *websocket.Conn, resp *http.Response, err error) error {
	if resp != nil && resp.Body != nil {
		_ = resp.Body.Close()
	}
	if c != nil {
		_ = c.CloseNow()
	}
	return err
}

// The tech-issued-code mode over HTTP (ADR-0145): the session options, and a
// session enrolled while the mode is on, which the ordinary accept refuses and
// the technician issues a code for.
func TestHTTPQuickAssistTechIssuedCode(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	base := "/api/v1/organizations/" + acme + "/quickassist"

	var so struct {
		CodeFromTech bool `json:"codeFromTech"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/quickassist/session-options", nil, &so)
	if so.CodeFromTech {
		t.Fatal("tech-issued code is on by default")
	}
	wantStatus(t, admin.do("PUT", "/api/v1/quickassist/session-options", "nope"), http.StatusBadRequest, "")
	admin.expect(http.StatusOK, "PUT", "/api/v1/quickassist/session-options", map[string]bool{"codeFromTech": true}, &so)
	if !so.CodeFromTech {
		t.Fatalf("set: %+v", so)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/quickassist/session-options", nil, &so)
	if !so.CodeFromTech {
		t.Fatal("the option did not persist")
	}

	// A link, enrolled while the mode is on, snapshots it.
	var made struct {
		Token string `json:"token"`
	}
	admin.expect(http.StatusCreated, "POST", base+"/links", map[string]any{"kind": "one_time", "name": "Support"}, &made)
	tr, _, err := h.deps.QuickAssist.Download(context.Background(), netip.MustParseAddr("192.0.2.10"), made.Token)
	if err != nil {
		t.Fatal(err)
	}
	pub, _, _ := ed25519.GenerateKey(rand.Reader)
	res, err := h.deps.QuickAssist.Enroll(context.Background(), netip.MustParseAddr("192.0.2.10"), quickassist.EnrollRequest{
		Ticket: base64.StdEncoding.EncodeToString(tr), PublicKey: base64.StdEncoding.EncodeToString(pub), Code: "424242", Consent: true,
		Facts: quickassist.Facts{Hostname: "front-desk", Platform: "linux", Elevated: true},
	})
	if err != nil {
		t.Fatal(err)
	}
	sid := res.SessionID

	// The ordinary accept-by-code path is refused; the technician issues the code.
	wantStatus(t, admin.do("POST", "/api/v1/quickassist/sessions/"+sid+"/accept", map[string]string{"code": "424242"}), http.StatusConflict, "tech_code")
	var issued struct {
		Code  string `json:"code"`
		State string `json:"state"`
	}
	admin.expect(http.StatusOK, "POST", "/api/v1/quickassist/sessions/"+sid+"/issue-code", nil, &issued)
	if len(issued.Code) != 6 {
		t.Fatalf("issued code: %+v", issued)
	}
	wantStatus(t, admin.do("POST", "/api/v1/quickassist/sessions/"+uuid.NewString()+"/issue-code", nil), http.StatusNotFound, "")
}

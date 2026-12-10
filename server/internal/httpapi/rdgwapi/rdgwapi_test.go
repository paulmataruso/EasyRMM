package rdgwapi

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/relay"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

const pass = "Zq9!kD3#vB7$xW2&mN5*pL8@tR4^yH6+sJ1_cF0-"

// fake is the service: it records what it was asked and answers what the test sets.
type fake struct {
	open     relay.DownloadInput
	opened   int
	res      *relay.NativeResult
	err      error
	avail    relay.Availability
	items    []*relay.Session
	ended    uuid.UUID
	settings relay.NativeSettings
	set      relay.NativeSettings
	org      relay.OrgNative
	orgID    uuid.UUID
	caller   access.Caller
}

func (f *fake) Download(_ context.Context, c access.Caller, in relay.DownloadInput) (*relay.NativeResult, error) {
	f.open, f.caller = in, c
	f.opened++
	return f.res, f.err
}
func (f *fake) DeviceAvailability(context.Context, access.Caller, uuid.UUID) (relay.Availability, error) {
	return f.avail, f.err
}
func (f *fake) ListDevice(_ context.Context, _ access.Caller, _ uuid.UUID, limit int) ([]*relay.Session, error) {
	if limit != sessionsLimit {
		return nil, errors.New("limit")
	}
	return f.items, f.err
}
func (f *fake) EndDevice(_ context.Context, _ access.Caller, id uuid.UUID) error {
	f.ended = id
	return f.err
}
func (f *fake) NativeSettings(context.Context) (relay.NativeSettings, error) {
	return f.settings, f.err
}
func (f *fake) SetNativeSettings(_ context.Context, _ access.Caller, in relay.NativeSettings) (relay.NativeSettings, error) {
	f.set = in
	return in, f.err
}
func (f *fake) OrgNativeFor(context.Context, access.Caller, uuid.UUID) (relay.OrgNative, error) {
	return f.org, f.err
}
func (f *fake) SetOrgNative(_ context.Context, _ access.Caller, id uuid.UUID, in relay.OrgNative) error {
	f.orgID, f.org = id, in
	return f.err
}

type stepUp struct{ err error }

func (s stepUp) StepUp(*http.Request) error { return s.err }

type env struct {
	mux  *http.ServeMux
	f    *fake
	step *stepUp
	web  uuid.UUID
}

func newEnv(t *testing.T) *env {
	t.Helper()
	f := &fake{res: &relay.NativeResult{SessionID: uuid.New(), RDPFile: relay.FileBytes("full address:s:pc-1\r\n"), FileType: relay.FileContentType, FileName: "pc-1.rdp", Label: "pc-1", ExpiresAt: time.Now().Add(2 * time.Minute)}}
	st := &stepUp{}
	mux := http.NewServeMux()
	New(f, stepProxy{st}).Register(mux)
	return &env{mux: mux, f: f, step: st, web: uuid.New()}
}

type stepProxy struct{ s *stepUp }

func (p stepProxy) StepUp(r *http.Request) error { return p.s.err }

// do sends a request as a signed-in person with a web session, or as an API key, or as nobody.
func (e *env) do(method, path, body string, who string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	if who != "" {
		id := &httpapi.Identity{Principal: mustPrincipal(), Scope: database.System, User: &auth.User{ID: uuid.New(), Email: "op@example.com"}}
		switch who {
		case "session":
			id.Session = &auth.Session{ID: e.web, State: auth.StateActive}
		case "key":
			id.APIKey = true
		case "pending":
			id.Session = &auth.Session{ID: e.web, State: auth.StateMFARequired}
		}
		req = req.WithContext(httpapi.WithTestIdentity(req.Context(), id))
	}
	w := httptest.NewRecorder()
	e.mux.ServeHTTP(w, req)
	return w
}

func mustPrincipal() *rbac.Principal {
	p, err := rbac.NewPrincipal(uuid.New(), []rbac.Assignment{{Role: rbac.RoleSuperAdmin}})
	if err != nil {
		panic(err)
	}
	return p
}

func code(w *httptest.ResponseRecorder) string {
	var e struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	_ = json.Unmarshal(w.Body.Bytes(), &e)
	return e.Error.Code
}

const devPath = "/api/v1/devices/3f2c1d00-1111-4222-8333-444455556666/remote-desktop-app"

// The download: a POST with a session, step-up first; the answer is never cached and holds the file; the request names the
// computer and the session and nothing else.
func TestDownload(t *testing.T) {
	e := newEnv(t)
	w := e.do("POST", devPath, "", "session")
	if w.Code != http.StatusCreated || w.Header().Get("Cache-Control") != "no-store" || !strings.HasPrefix(w.Header().Get("Content-Type"), "application/json") {
		t.Fatalf("%d %v %s", w.Code, w.Header(), w.Body)
	}
	var got map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil || got["rdpFile"] != base64.StdEncoding.EncodeToString(relay.FileBytes("full address:s:pc-1\r\n")) || got["fileContentType"] != "application/x-rdp" || got["fileName"] != "pc-1.rdp" || got["label"] != "pc-1" || got["sessionId"] == "" {
		t.Errorf("answer %s %v", w.Body, err)
	}
	if _, ok := got["password"]; ok {
		t.Error("a device download has no password")
	}
	if e.f.open.Kind != hvaccess.KindDeviceRDP || e.f.open.Host.String() != "3f2c1d00-1111-4222-8333-444455556666" || e.f.open.WebSession != e.web || e.f.open.VMID != "" {
		t.Errorf("the service was asked %+v", e.f.open)
	}
	// A GET is not a download: nothing is minted by a link or a prefetch.
	if w := e.do("GET", devPath, "", "session"); w.Code != http.StatusOK || e.f.opened != 1 {
		t.Errorf("GET: %d, %d mints", w.Code, e.f.opened)
	}
}

// Refusals: no sign-in, a pending sign-in, an API key (the token is bound to a web session), no step-up, a bad ID, a service error.
func TestDownloadRefusals(t *testing.T) {
	e := newEnv(t)
	if w := e.do("POST", devPath, "", ""); w.Code != http.StatusUnauthorized {
		t.Errorf("no identity: %d", w.Code)
	}
	if w := e.do("POST", devPath, "", "pending"); w.Code != http.StatusForbidden {
		t.Errorf("a half signed-in session: %d", w.Code)
	}
	if w := e.do("POST", devPath, "", "key"); w.Code != http.StatusForbidden {
		t.Errorf("an API key: %d", w.Code)
	}
	e.step.err = httpapi.ErrStepUpRequired
	if w := e.do("POST", devPath, "", "session"); w.Code != http.StatusUnauthorized || code(w) != "step_up_required" {
		t.Errorf("no step-up: %d %s", w.Code, w.Body)
	}
	e.step.err = nil
	if e.f.opened != 0 {
		t.Error("a refused request minted a token")
	}
	if w := e.do("POST", "/api/v1/devices/not-a-uuid/remote-desktop-app", "", "session"); w.Code != http.StatusNotFound && w.Code != http.StatusBadRequest && w.Code != http.StatusUnprocessableEntity {
		t.Errorf("a bad ID: %d", w.Code)
	}
	e.f.err = apperr.NotFound()
	if w := e.do("POST", devPath, "", "session"); w.Code != http.StatusNotFound {
		t.Errorf("a service refusal: %d", w.Code)
	}
	e.f.err = apperr.Forbidden()
	if w := e.do("POST", devPath, "", "session"); w.Code != http.StatusForbidden {
		t.Errorf("forbidden: %d", w.Code)
	}
	e.f.err = errors.New("boom")
	if w := e.do("POST", devPath, "", "session"); w.Code != http.StatusInternalServerError || strings.Contains(w.Body.String(), "boom") {
		t.Errorf("an unexpected error: %d %s", w.Code, w.Body)
	}
}

// A console's one-time password is written once, in the answer, and the result is zeroed by the write.
func TestWriteNativeCarriesThePasswordOnce(t *testing.T) {
	res := &relay.NativeResult{SessionID: uuid.New(), RDPFile: relay.FileBytes("x"), Account: "EasyRMM-C-0a1b2c3d", Password: hvaccess.Secret(pass), ExpiresAt: time.Now()}
	w := httptest.NewRecorder()
	if err := WriteNative(w, res); err != nil {
		t.Fatal(err)
	}
	if strings.Count(w.Body.String(), "kD3#vB7$xW2") != 1 || w.Header().Get("Cache-Control") != "no-store" || w.Header().Get("Pragma") != "no-cache" {
		t.Errorf("%v %s", w.Header(), w.Body)
	}
	var got map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil || got["password"] != pass || got["account"] != "EasyRMM-C-0a1b2c3d" {
		t.Errorf("answer %v %v", got, err)
	}
	for _, b := range res.Password {
		if b != 0 {
			t.Fatal("the result kept the password after the write")
		}
	}
	// A plain marshal of a result never writes it.
	res = &relay.NativeResult{Password: hvaccess.Secret(pass)}
	if b, _ := json.Marshal(res); strings.Contains(string(b), pass) {
		t.Error("a marshal wrote the password")
	}
}

func TestAvailabilityListEnd(t *testing.T) {
	e := newEnv(t)
	e.f.avail = relay.Availability{Code: "native_off", Text: "off"}
	w := e.do("GET", devPath, "", "session")
	var av relay.Availability
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &av) != nil || av.Available || av.Code != "native_off" {
		t.Errorf("availability %d %s", w.Code, w.Body)
	}
	id := uuid.New()
	e.f.items = []*relay.Session{{ID: id, Front: "native", Kind: hvaccess.KindDeviceRDP}}
	w = e.do("GET", devPath+"/sessions", "", "session")
	if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), id.String()) || !strings.Contains(w.Body.String(), `"front":"native"`) {
		t.Errorf("list %d %s", w.Code, w.Body)
	}
	w = e.do("DELETE", "/api/v1/remote-desktop-app/sessions/"+id.String(), "", "session")
	if w.Code != http.StatusNoContent || e.f.ended != id {
		t.Errorf("end %d %v", w.Code, e.f.ended)
	}
	if w := e.do("DELETE", "/api/v1/remote-desktop-app/sessions/zzz", "", "session"); w.Code == http.StatusNoContent {
		t.Error("a bad session ID ended something")
	}
	e.f.err = apperr.NotFound()
	for _, p := range [][2]string{{"GET", devPath}, {"GET", devPath + "/sessions"}, {"DELETE", "/api/v1/remote-desktop-app/sessions/" + id.String()}} {
		if w := e.do(p[0], p[1], "", "session"); w.Code != http.StatusNotFound {
			t.Errorf("%v: %d", p, w.Code)
		}
	}
	if w := e.do("GET", "/api/v1/devices/zzz/remote-desktop-app/sessions", "", "session"); w.Code == http.StatusOK {
		t.Error("a bad device ID")
	}
	if w := e.do("GET", "/api/v1/devices/zzz/remote-desktop-app", "", "session"); w.Code == http.StatusOK {
		t.Error("a bad device ID")
	}
	if w := e.do("GET", devPath, "", ""); w.Code != http.StatusUnauthorized {
		t.Errorf("no sign-in: %d", w.Code)
	}
}

func TestSettings(t *testing.T) {
	e := newEnv(t)
	e.f.settings = relay.NativeSettings{Enabled: true, TokenSeconds: 120}
	// The platform's: reading needs settings.manage platform-wide (the super administrator here), writing needs step-up too.
	if w := e.do("GET", "/api/v1/remote-desktop-app/settings", "", "session"); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), `"tokenSeconds":120`) {
		t.Errorf("get %d %s", w.Code, w.Body)
	}
	if w := e.do("PUT", "/api/v1/remote-desktop-app/settings", `{"enabled":false,"tokenSeconds":60}`, "session"); w.Code != http.StatusOK || e.f.set.TokenSeconds != 60 || e.f.set.Enabled {
		t.Errorf("put %d %s %+v", w.Code, w.Body, e.f.set)
	}
	if w := e.do("PUT", "/api/v1/remote-desktop-app/settings", `{"enabled":true,"bogus":1}`, "session"); w.Code == http.StatusOK {
		t.Error("an unknown field was accepted")
	}
	e.step.err = httpapi.ErrStepUpRequired
	if w := e.do("PUT", "/api/v1/remote-desktop-app/settings", `{"enabled":true,"tokenSeconds":60}`, "session"); w.Code != http.StatusUnauthorized {
		t.Errorf("put without step-up: %d", w.Code)
	}
	e.step.err = nil
	e.f.err = apperr.Forbidden()
	if w := e.do("PUT", "/api/v1/remote-desktop-app/settings", `{"enabled":true,"tokenSeconds":60}`, "session"); w.Code != http.StatusForbidden {
		t.Errorf("put refused: %d", w.Code)
	}
	if w := e.do("GET", "/api/v1/remote-desktop-app/settings", "", "session"); w.Code != http.StatusForbidden {
		t.Errorf("get refused: %d", w.Code)
	}
	e.f.err = nil

	// The organization's.
	org := uuid.New()
	op := "/api/v1/organizations/" + org.String() + "/remote-desktop-app/settings"
	e.f.org = relay.OrgNative{Enabled: true, ConsolePassword: true}
	if w := e.do("GET", op, "", "session"); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), `"nativeConsolePassword":true`) {
		t.Errorf("org get %d %s", w.Code, w.Body)
	}
	if w := e.do("PUT", op, `{"nativeEnabled":true,"nativeSameAddress":true,"nativeConsolePassword":false}`, "session"); w.Code != http.StatusOK || e.f.orgID != org || !e.f.org.SameAddress || e.f.org.ConsolePassword {
		t.Errorf("org put %d %s %+v", w.Code, w.Body, e.f.org)
	}
	if w := e.do("PUT", op, `not json`, "session"); w.Code == http.StatusOK {
		t.Error("bad JSON")
	}
	e.step.err = httpapi.ErrStepUpRequired
	if w := e.do("PUT", op, `{"nativeEnabled":true}`, "session"); w.Code != http.StatusUnauthorized {
		t.Errorf("org put without step-up: %d", w.Code)
	}
	e.step.err = nil
	e.f.err = apperr.NotFound()
	if w := e.do("GET", op, "", "session"); w.Code != http.StatusNotFound {
		t.Errorf("org get refused: %d", w.Code)
	}
	if w := e.do("PUT", op, `{"nativeEnabled":true}`, "session"); w.Code != http.StatusNotFound {
		t.Errorf("org put refused: %d", w.Code)
	}
	if w := e.do("GET", "/api/v1/organizations/zzz/remote-desktop-app/settings", "", "session"); w.Code == http.StatusOK {
		t.Error("bad org ID")
	}
	if w := e.do("PUT", "/api/v1/organizations/zzz/remote-desktop-app/settings", `{}`, "session"); w.Code == http.StatusOK {
		t.Error("bad org ID")
	}
}

// Every route is behind the sign-in: no identity, no answer.
func TestEveryRouteNeedsASignIn(t *testing.T) {
	e := newEnv(t)
	id := uuid.New().String()
	for _, p := range [][2]string{
		{"POST", devPath}, {"GET", devPath}, {"GET", devPath + "/sessions"}, {"DELETE", "/api/v1/remote-desktop-app/sessions/" + id},
		{"GET", "/api/v1/remote-desktop-app/settings"}, {"PUT", "/api/v1/remote-desktop-app/settings"},
		{"GET", "/api/v1/organizations/" + id + "/remote-desktop-app/settings"}, {"PUT", "/api/v1/organizations/" + id + "/remote-desktop-app/settings"},
	} {
		if w := e.do(p[0], p[1], "{}", ""); w.Code != http.StatusUnauthorized {
			t.Errorf("%v: %d", p, w.Code)
		}
	}
	if e.f.opened != 0 {
		t.Error("an unauthenticated request minted")
	}
}

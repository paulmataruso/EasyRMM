//go:build integration

package tlsdnsapi

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"

	"github.com/caddyserver/certmagic"
	"github.com/google/uuid"
	"github.com/libdns/libdns"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/internal/tlsdns"
)

// stepper is the session resolver's part that says whether a session was stepped up.
type stepper struct{ ok bool }

func (s *stepper) Authenticate(context.Context, string) (*auth.Session, *auth.User, error) {
	return nil, nil, errors.New("not used")
}
func (s *stepper) LoadPrincipal(context.Context, uuid.UUID) (*rbac.Principal, error) {
	return nil, errors.New("not used")
}
func (s *stepper) CheckStepUp(*auth.Session) error {
	if s.ok {
		return nil
	}
	return errors.New("not stepped up")
}

type dnsHost struct{ err error }

func (d dnsHost) AppendRecords(_ context.Context, _ string, recs []libdns.Record) ([]libdns.Record, error) {
	return recs, d.err
}
func (d dnsHost) DeleteRecords(_ context.Context, _ string, recs []libdns.Record) ([]libdns.Record, error) {
	return recs, nil
}

type rig struct {
	t        *testing.T
	mux      *http.ServeMux
	step     *stepper
	host     *dnsHost
	identity *httpapi.Identity
}

func newRig(t *testing.T) *rig {
	t.Helper()
	inst := testdb.New(t)
	key := make([]byte, secrets.KeySize)
	_, _ = rand.Read(key)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: key})
	if err != nil {
		t.Fatal(err)
	}
	r := &rig{t: t, step: &stepper{ok: true}, host: &dnsHost{}}
	svc := tlsdns.New(tlsdns.Deps{DB: inst.DB, Sealer: sealer, Audit: audit.New(inst.DB, nil),
		Resolve: func(context.Context, string) ([]netip.Addr, error) {
			return []netip.Addr{netip.MustParseAddr("192.0.2.53")}, nil
		},
		NewProvider: func(string, string, string, []byte) (certmagic.DNSProvider, []string, error) {
			return struct {
				libdns.RecordAppender
				libdns.RecordDeleter
			}{r.host, r.host}, nil, nil
		}})
	sessions, err := httpapi.NewSessions(r.step, key, nil, false)
	if err != nil {
		t.Fatal(err)
	}
	inner := http.NewServeMux()
	New(svc, sessions).Register(inner)
	r.mux = http.NewServeMux()
	r.mux.HandleFunc("/", func(w http.ResponseWriter, req *http.Request) {
		if r.identity != nil {
			req = req.WithContext(httpapi.WithTestIdentity(req.Context(), r.identity))
		}
		inner.ServeHTTP(w, req)
	})
	r.as(rbac.RoleSuperAdmin)
	return r
}

func (r *rig) as(role rbac.Role) {
	r.t.Helper()
	uid := uuid.New()
	a := rbac.Assignment{Role: role}
	if role != rbac.RoleSuperAdmin {
		a.OrganizationID = uuid.New()
	}
	p, err := rbac.NewPrincipal(uid, []rbac.Assignment{a})
	if err != nil {
		r.t.Fatal(err)
	}
	r.identity = &httpapi.Identity{User: &auth.User{ID: uid, Email: "who@example.com", Status: "active"},
		Session: &auth.Session{State: auth.StateActive, ID: uuid.New(), UserID: uid}, Principal: p, Scope: auth.DataScope(p)}
}

func (r *rig) do(method, path string, body any) *httptest.ResponseRecorder {
	r.t.Helper()
	var buf bytes.Buffer
	if body != nil {
		_ = json.NewEncoder(&buf).Encode(body)
	}
	req := httptest.NewRequest(method, path, &buf)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	w := httptest.NewRecorder()
	r.mux.ServeHTTP(w, req)
	return w
}

func code(w *httptest.ResponseRecorder) string {
	var e struct {
		Error struct{ Code string } `json:"error"`
	}
	_ = json.Unmarshal(w.Body.Bytes(), &e)
	return e.Error.Code
}

func rfcBody(zone string) map[string]any {
	return map[string]any{"provider": "rfc2136", "rfc2136": map[string]any{"server": "ns1.example.com", "zone": zone, "keyName": "acme.", "keySecret": "c2VjcmV0", "algorithm": "hmac-sha256"}}
}

func TestDNSCredentialRoutes(t *testing.T) {
	r := newRig(t)
	base := "/api/v1/settings/dns-providers"

	// Nothing yet: an empty list, not null.
	if w := r.do("GET", base, nil); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), `"credentials":[]`) {
		t.Fatalf("empty list: %d %s", w.Code, w.Body)
	}

	w := r.do("POST", base, rfcBody("example.com"))
	var made struct {
		Credential tlsdns.Credential `json:"credential"`
		TestResult string            `json:"testResult"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &made); err != nil || w.Code != http.StatusCreated || made.TestResult != "ok" || made.Credential.Zone != "example.com" {
		t.Fatalf("create: %d %s", w.Code, w.Body)
	}
	for _, secret := range []string{"c2VjcmV0", "keySecret", "apiToken"} {
		if strings.Contains(w.Body.String(), secret) {
			t.Errorf("the answer to a save holds %q", secret)
		}
	}
	id := made.Credential.ID.String()
	if w := r.do("GET", base, nil); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), id) || strings.Contains(w.Body.String(), "c2VjcmV0") {
		t.Errorf("list: %d %s", w.Code, w.Body)
	}

	// A test that fails is reported by its reason, not as an error.
	r.host.err = errors.New("dns: connection refused")
	w = r.do("POST", base+"/"+id+"/test", nil)
	if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), `"testResult":"refused"`) {
		t.Errorf("retest: %d %s", w.Code, w.Body)
	}
	r.host.err = nil

	w = r.do("PUT", base+"/"+id, map[string]any{"provider": "cloudflare", "cloudflare": map[string]any{"zone": "example.org", "apiToken": "tok"}})
	if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "example.org") {
		t.Errorf("replace: %d %s", w.Code, w.Body)
	}

	// What the service refuses becomes the answer the page can show.
	for _, tc := range []struct {
		name         string
		method, path string
		body         any
		status       int
		code         string
	}{
		{"a body with an unknown field", "POST", base, map[string]any{"bogus": 1}, http.StatusUnprocessableEntity, "validation_failed"},
		{"a provider that is not known", "POST", base, map[string]any{"provider": "route53"}, http.StatusUnprocessableEntity, "validation_failed"},
		{"a zone that is not one", "POST", base, rfcBody("com"), http.StatusUnprocessableEntity, "validation_failed"},
		{"an algorithm that is not allowed", "POST", base, map[string]any{"provider": "rfc2136", "rfc2136": map[string]any{"server": "ns1", "zone": "a.example", "keyName": "k", "keySecret": "s", "algorithm": "hmac-md5"}}, http.StatusUnprocessableEntity, "validation_failed"},
		{"the metadata address", "POST", base, map[string]any{"provider": "rfc2136", "rfc2136": map[string]any{"server": "169.254.169.254", "zone": "a.example", "keyName": "k", "keySecret": "s", "algorithm": "hmac-sha256"}}, http.StatusUnprocessableEntity, "validation_failed"},
		{"a field that is missing", "POST", base, map[string]any{"provider": "cloudflare"}, http.StatusUnprocessableEntity, "validation_failed"},
		{"a zone that has a credential", "POST", base, map[string]any{"provider": "cloudflare", "cloudflare": map[string]any{"zone": "example.org", "apiToken": "t"}}, http.StatusConflict, "duplicate_zone"},
		{"a replacement that is not valid", "PUT", base + "/" + id, map[string]any{"provider": "route53"}, http.StatusUnprocessableEntity, "validation_failed"},
		{"a replacement body with an unknown field", "PUT", base + "/" + id, map[string]any{"bogus": 1}, http.StatusUnprocessableEntity, "validation_failed"},
		{"a replacement of one that is not there", "PUT", base + "/" + uuid.NewString(), map[string]any{"provider": "cloudflare", "cloudflare": map[string]any{"zone": "x.example", "apiToken": "t"}}, http.StatusNotFound, "not_found"},
		{"a replacement with a bad id", "PUT", base + "/nope", map[string]any{}, http.StatusUnprocessableEntity, "validation_failed"},
		{"a removal with a bad id", "DELETE", base + "/nope", nil, http.StatusUnprocessableEntity, "validation_failed"},
		{"a removal of one that is not there", "DELETE", base + "/" + uuid.NewString(), nil, http.StatusNotFound, "not_found"},
		{"a test with a bad id", "POST", base + "/nope/test", nil, http.StatusUnprocessableEntity, "validation_failed"},
		{"a test of one that is not there", "POST", base + "/" + uuid.NewString() + "/test", nil, http.StatusNotFound, "not_found"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if w := r.do(tc.method, tc.path, tc.body); w.Code != tc.status || code(w) != tc.code {
				t.Errorf("%s %s: %d %s", tc.method, tc.path, w.Code, w.Body)
			}
		})
	}

	// Saving, replacing and removing need the second factor again; reading and testing do not.
	r.step.ok = false
	for _, c := range []struct{ method, path string }{{"POST", base}, {"PUT", base + "/" + id}, {"DELETE", base + "/" + id}} {
		if w := r.do(c.method, c.path, rfcBody("example.net")); w.Code != http.StatusUnauthorized || code(w) != "step_up_required" {
			t.Errorf("%s without a step-up: %d %s", c.method, w.Code, w.Body)
		}
	}
	if w := r.do("GET", base, nil); w.Code != http.StatusOK {
		t.Errorf("list needs no step-up: %d", w.Code)
	}
	if w := r.do("POST", base+"/"+id+"/test", nil); w.Code != http.StatusOK {
		t.Errorf("a test needs no step-up: %d", w.Code)
	}
	r.step.ok = true

	// Only a super administrator manages settings.
	r.as(rbac.RoleTechnician)
	for _, c := range []struct{ method, path string }{{"GET", base}, {"POST", base}, {"PUT", base + "/" + id}, {"DELETE", base + "/" + id}, {"POST", base + "/" + id + "/test"}} {
		if w := r.do(c.method, c.path, map[string]any{}); w.Code != http.StatusForbidden {
			t.Errorf("%s %s as a technician: %d", c.method, c.path, w.Code)
		}
	}
	r.as(rbac.RoleSuperAdmin)
	if w := r.do("DELETE", base+"/"+id, nil); w.Code != http.StatusNoContent {
		t.Errorf("delete: %d %s", w.Code, w.Body)
	}
	r.identity = nil
	if w := r.do("GET", base, nil); w.Code != http.StatusUnauthorized {
		t.Errorf("signed out: %d", w.Code)
	}
}

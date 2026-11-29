package ssoapi

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/sso"
)

func TestToLogin(t *testing.T) {
	r := httptest.NewRequest("GET", "/callback", nil)
	w := httptest.NewRecorder()
	toLogin(w, r, nil)
	if w.Code != http.StatusSeeOther || w.Header().Get("Location") != "/login" {
		t.Errorf("empty: %d %s", w.Code, w.Header().Get("Location"))
	}
	if w.Header().Get("Cache-Control") != "no-store" {
		t.Error("missing Cache-Control")
	}

	r2 := httptest.NewRequest("GET", "/callback", nil)
	w2 := httptest.NewRecorder()
	toLogin(w2, r2, url.Values{"returnTo": {"/settings"}})
	loc := w2.Header().Get("Location")
	if loc != "/login?returnTo=%2Fsettings" {
		t.Errorf("with params: %s", loc)
	}
}

func TestFailedWithSSOFailure(t *testing.T) {
	r := httptest.NewRequest("GET", "/callback", nil)
	w := httptest.NewRecorder()
	failed(w, r, &sso.Failure{Code: "domain"})
	loc := w.Header().Get("Location")
	if loc != "/login?sso_error=domain" {
		t.Errorf("failure location = %s", loc)
	}
}

func TestFailedWithGenericError(t *testing.T) {
	w := httptest.NewRecorder()
	r := httptest.NewRequest("GET", "/callback", nil)
	failed(w, r, errors.New("boom"))
	loc := w.Header().Get("Location")
	if loc != "/login?sso_error=error" {
		t.Errorf("generic error location = %s", loc)
	}
}

func TestSAMLSLORedirects(t *testing.T) {
	a := &API{}
	w := httptest.NewRecorder()
	r := httptest.NewRequest("GET", sso.SAMLSLOPath, nil)
	a.samlSLO(w, r)
	if w.Code != http.StatusSeeOther || w.Header().Get("Location") != "/login" {
		t.Errorf("SLO: %d %s", w.Code, w.Header().Get("Location"))
	}
}

func TestMaxACSBytesIs1MB(t *testing.T) {
	if maxACSBytes != 1<<20 {
		t.Errorf("maxACSBytes = %d", maxACSBytes)
	}
}

func TestStartBadPathID(t *testing.T) {
	a := &API{}
	r := httptest.NewRequest("GET", "/api/v1/auth/sso/not-uuid/start", nil)
	r.SetPathValue("id", "not-uuid")
	w := httptest.NewRecorder()
	a.start(w, r)
	loc := w.Header().Get("Location")
	if loc != "/login?sso_error=unavailable" {
		t.Errorf("start bad id: %s", loc)
	}
}

func TestSAMLStartBadPathID(t *testing.T) {
	a := &API{}
	r := httptest.NewRequest("GET", "/api/v1/auth/saml/not-uuid/start", nil)
	r.SetPathValue("id", "not-uuid")
	w := httptest.NewRecorder()
	a.samlStart(w, r)
	loc := w.Header().Get("Location")
	if loc != "/login?sso_error=unavailable" {
		t.Errorf("saml start bad id: %s", loc)
	}
}

func TestToLoginWithMultipleParams(t *testing.T) {
	r := httptest.NewRequest("GET", "/callback", nil)
	w := httptest.NewRecorder()
	toLogin(w, r, url.Values{"sso_error": {"expired"}, "returnTo": {"/devices"}})
	loc := w.Header().Get("Location")
	u, err := url.Parse(loc)
	if err != nil {
		t.Fatal(err)
	}
	if u.Path != "/login" {
		t.Errorf("path = %s", u.Path)
	}
	if u.Query().Get("sso_error") != "expired" {
		t.Errorf("sso_error = %s", u.Query().Get("sso_error"))
	}
	if u.Query().Get("returnTo") != "/devices" {
		t.Errorf("returnTo = %s", u.Query().Get("returnTo"))
	}
}

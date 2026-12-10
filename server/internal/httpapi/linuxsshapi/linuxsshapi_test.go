package linuxsshapi

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/linuxssh"
)

type fake struct {
	device uuid.UUID
	org    bool
	err    error
}

func (f *fake) ListBackups(_ context.Context, _ access.Caller, device uuid.UUID, organization bool) ([]linuxssh.Backup, error) {
	f.device, f.org = device, organization
	if f.err != nil {
		return nil, f.err
	}
	return []linuxssh.Backup{{Fingerprint: "SHA256:abc"}}, nil
}

func get(t *testing.T, a *API, id, query string) (*httptest.ResponseRecorder, error) {
	t.Helper()
	w := httptest.NewRecorder()
	r := httptest.NewRequest(http.MethodGet, "/api/v1/devices/"+id+"/ssh-keys"+query, nil)
	r.SetPathValue("id", id)
	return w, a.list(w, r)
}

func TestListAnswersTheBackupsOfTheComputerWithNoStore(t *testing.T) {
	f := &fake{}
	id := uuid.New()
	w, err := get(t, New(f), id.String(), "")
	if err != nil || w.Code != http.StatusOK {
		t.Fatalf("%d %v", w.Code, err)
	}
	if f.device != id || f.org {
		t.Errorf("asked for %s, organization %v", f.device, f.org)
	}
	if w.Header().Get("Cache-Control") != "no-store" {
		t.Errorf("cache %q", w.Header().Get("Cache-Control"))
	}
	var body struct {
		Keys []struct {
			Fingerprint string `json:"fingerprint"`
		} `json:"keys"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &body); err != nil || len(body.Keys) != 1 || body.Keys[0].Fingerprint != "SHA256:abc" {
		t.Errorf("body %q: %v", w.Body.String(), err)
	}
	if strings.Contains(w.Body.String(), "PRIVATE KEY") {
		t.Error("a private key in the list")
	}
}

func TestTheOrganizationScopeIsAskedOnlyWhenNamed(t *testing.T) {
	f := &fake{}
	if _, err := get(t, New(f), uuid.NewString(), "?scope=organization"); err != nil || !f.org {
		t.Errorf("organization scope: %v %v", f.org, err)
	}
	if _, err := get(t, New(f), uuid.NewString(), "?scope=other"); err != nil || f.org {
		t.Errorf("another scope: %v %v", f.org, err)
	}
}

func TestABadIDOrAServiceErrorIsReturnedAndNothingIsWritten(t *testing.T) {
	f := &fake{}
	if w, err := get(t, New(f), "nope", ""); err == nil || w.Body.Len() != 0 || f.device != uuid.Nil {
		t.Errorf("a bad ID: %v", err)
	}
	f.err = apperr.NotFound()
	w, err := get(t, New(f), uuid.NewString(), "")
	if !errors.Is(err, apperr.ErrNotFound) || w.Body.Len() != 0 {
		t.Errorf("a service error: %v %q", err, w.Body.String())
	}
}

func TestRegisterMountsTheRouteBehindASignedInSession(t *testing.T) {
	mux := http.NewServeMux()
	New(&fake{}).Register(mux)
	w := httptest.NewRecorder()
	mux.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/api/v1/devices/"+uuid.NewString()+"/ssh-keys", nil))
	if w.Code != http.StatusUnauthorized && w.Code != http.StatusForbidden {
		t.Errorf("without a session: %d", w.Code)
	}
}

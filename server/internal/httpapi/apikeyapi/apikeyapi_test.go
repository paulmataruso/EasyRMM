package apikeyapi

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apikeys"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

type fakeService struct {
	created  *apikeys.CreateResult
	keys     []apikeys.Key
	revoked  bool
	err      error
	lastName string
}

func (f *fakeService) Create(_ context.Context, _ uuid.UUID, name string, _ *time.Time) (*apikeys.CreateResult, error) {
	f.lastName = name
	if f.err != nil {
		return nil, f.err
	}
	return f.created, nil
}

func (f *fakeService) List(_ context.Context, _ uuid.UUID) ([]apikeys.Key, error) {
	if f.err != nil {
		return nil, f.err
	}
	return f.keys, nil
}

func (f *fakeService) Revoke(_ context.Context, _, _ uuid.UUID) error {
	if f.err != nil {
		return f.err
	}
	f.revoked = true
	return nil
}

func withSession(r *http.Request) *http.Request {
	userID := uuid.New()
	id := &httpapi.Identity{
		User:    &auth.User{ID: userID, Email: "test@example.com", Status: "active"},
		Session: &auth.Session{State: auth.StateActive, ID: uuid.New(), UserID: userID},
	}
	return r.WithContext(httpapi.WithTestIdentity(r.Context(), id))
}

func newTestAPI(svc service) *API { return &API{svc: svc} }

func TestCreateKey(t *testing.T) {
	svc := &fakeService{
		created: &apikeys.CreateResult{
			Key:       apikeys.Key{ID: uuid.New(), Name: "my-key", Prefix: "abcd1234"},
			Plaintext: "abcd1234-full-token-here",
		},
	}
	api := newTestAPI(svc)
	mux := http.NewServeMux()
	api.Register(mux)

	body := `{"name":"my-key"}`
	req := httptest.NewRequest(http.MethodPost, "/api/v1/api-keys", strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	req = withSession(req)
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, req)

	if rec.Code != http.StatusCreated {
		t.Fatalf("expected 201, got %d: %s", rec.Code, rec.Body.String())
	}
	var result apikeys.CreateResult
	if err := json.NewDecoder(rec.Body).Decode(&result); err != nil {
		t.Fatal(err)
	}
	if result.Plaintext == "" {
		t.Fatal("plaintext token not returned")
	}
}

func TestCreateKeyValidation(t *testing.T) {
	svc := &fakeService{}
	api := newTestAPI(svc)
	mux := http.NewServeMux()
	api.Register(mux)

	body := `{"name":""}`
	req := httptest.NewRequest(http.MethodPost, "/api/v1/api-keys", strings.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	req = withSession(req)
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, req)

	if rec.Code != http.StatusUnprocessableEntity {
		t.Fatalf("expected 422, got %d: %s", rec.Code, rec.Body.String())
	}
}

func TestListKeys(t *testing.T) {
	svc := &fakeService{
		keys: []apikeys.Key{{ID: uuid.New(), Name: "k1", Prefix: "aaaabbbb"}},
	}
	api := newTestAPI(svc)
	mux := http.NewServeMux()
	api.Register(mux)

	req := httptest.NewRequest(http.MethodGet, "/api/v1/api-keys", nil)
	req = withSession(req)
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
}

func TestRevokeKey(t *testing.T) {
	svc := &fakeService{}
	api := newTestAPI(svc)
	mux := http.NewServeMux()
	api.Register(mux)

	req := httptest.NewRequest(http.MethodDelete, "/api/v1/api-keys/"+uuid.NewString(), nil)
	req = withSession(req)
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	if !svc.revoked {
		t.Fatal("revoke was not called")
	}
}

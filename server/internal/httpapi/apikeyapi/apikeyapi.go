// Package apikeyapi exposes API key management endpoints (ADR-0088).
package apikeyapi

import (
	"context"
	"errors"
	"net/http"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apikeys"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// service is the subset of apikeys.Service the handlers need.
type service interface {
	Create(ctx context.Context, userID uuid.UUID, name string, expiresAt *time.Time) (*apikeys.CreateResult, error)
	List(ctx context.Context, userID uuid.UUID) ([]apikeys.Key, error)
	Revoke(ctx context.Context, userID, keyID uuid.UUID) error
}

// API serves the API key routes.
type API struct {
	svc service
}

// New builds the API.
func New(svc *apikeys.Service) *API { return &API{svc: svc} }

// Register mounts the routes. Every route requires a fully signed-in session.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("POST /api/v1/api-keys", a.create)
	r("GET /api/v1/api-keys", a.list)
	r("DELETE /api/v1/api-keys/{id}", a.revoke)
}

type createRequest struct {
	Name      string     `json:"name"`
	ExpiresAt *time.Time `json:"expiresAt,omitempty"`
}

func (a *API) create(w http.ResponseWriter, r *http.Request) error {
	var req createRequest
	if err := httpapi.DecodeJSON(w, r, &req); err != nil {
		return err
	}
	if req.Name == "" {
		return httpapi.Validation(map[string]string{"name": "is required"})
	}
	if len(req.Name) > 120 {
		return httpapi.Validation(map[string]string{"name": "must be 120 characters or fewer"})
	}
	if req.ExpiresAt != nil && req.ExpiresAt.Before(time.Now()) {
		return httpapi.Validation(map[string]string{"expiresAt": "must be in the future"})
	}

	id := httpapi.IdentityFrom(r.Context())
	result, err := a.svc.Create(r.Context(), id.User.ID, req.Name, req.ExpiresAt)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, result)
	return nil
}

func (a *API) list(w http.ResponseWriter, r *http.Request) error {
	id := httpapi.IdentityFrom(r.Context())
	keys, err := a.svc.List(r.Context(), id.User.ID)
	if err != nil {
		return err
	}
	if keys == nil {
		keys = []apikeys.Key{}
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[apikeys.Key]{Items: keys})
	return nil
}

func (a *API) revoke(w http.ResponseWriter, r *http.Request) error {
	keyID, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	id := httpapi.IdentityFrom(r.Context())
	if err := a.svc.Revoke(r.Context(), id.User.ID, keyID); err != nil {
		if errors.Is(err, apikeys.ErrKeyNotFound) {
			return httpapi.ErrNotFound
		}
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]string{"status": "revoked"})
	return nil
}

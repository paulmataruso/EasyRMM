// Package linuxsshapi serves the Linux SSH module's own data: the keys EasyRMM backed up from a computer (ADR-0102).
// The module's actions run through the winmod routes; this is the one read they do not have.
package linuxsshapi

import (
	"context"
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/linuxssh"
)

// Keys lists backed-up keys (linuxssh.Service).
type Keys interface {
	ListBackups(ctx context.Context, c access.Caller, device uuid.UUID, organization bool) ([]linuxssh.Backup, error)
}

// API serves the routes.
type API struct{ svc Keys }

// New builds the API.
func New(svc Keys) *API { return &API{svc: svc} }

// Register mounts GET /api/v1/devices/{id}/ssh-keys, with ?scope=organization for the organization's other computers.
func (a *API) Register(mux *http.ServeMux) {
	mux.Handle("GET /api/v1/devices/{id}/ssh-keys", httpapi.RequireActive(httpapi.Handle(a.list)))
}

func (a *API) list(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	keys, err := a.svc.ListBackups(r.Context(), httpapi.Caller(r), id, r.URL.Query().Get("scope") == "organization")
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"keys": keys})
	return nil
}

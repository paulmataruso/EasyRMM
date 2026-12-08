// Package rdgwapi serves the routes of the Remote Desktop app (ADR-0107): the download of a computer's own remote desktop as a
// signed .rdp file, the list and the end of its sessions, and the settings. It does not depend on remote access (MeshCentral):
// it is registered whether or not that is on. The gateway's own endpoint (/remoteDesktopGateway/) is the edge's, not this
// package's; a VM's native console and guest RDP are the Hyper-V relay's route with front "native".
package rdgwapi

import (
	"context"
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/relay"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Service is what the routes ask of the native front end (relay.Service).
type Service interface {
	OpenNative(ctx context.Context, c access.Caller, in relay.NativeInput) (*relay.NativeResult, error)
	DeviceAvailability(ctx context.Context, c access.Caller, device uuid.UUID) (relay.Availability, error)
	ListDevice(ctx context.Context, c access.Caller, device uuid.UUID, limit int) ([]*relay.Session, error)
	EndDevice(ctx context.Context, c access.Caller, session uuid.UUID) error
	NativeSettings(ctx context.Context) (relay.NativeSettings, error)
	SetNativeSettings(ctx context.Context, c access.Caller, in relay.NativeSettings) (relay.NativeSettings, error)
	OrgNativeFor(ctx context.Context, c access.Caller, org uuid.UUID) (relay.OrgNative, error)
	SetOrgNative(ctx context.Context, c access.Caller, org uuid.UUID, in relay.OrgNative) error
}

// StepUp is what the API asks of the session (httpapi.Sessions).
type StepUp interface {
	StepUp(r *http.Request) error
}

// API serves the routes.
type API struct {
	svc    Service
	stepUp StepUp
}

// New builds the API.
func New(svc Service, stepUp StepUp) *API { return &API{svc: svc, stepUp: stepUp} }

// sessionsLimit is how many sessions a list answers.
const sessionsLimit = 50

// Register mounts the routes. Every route requires a fully signed-in session; the service checks the rights.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("POST /api/v1/devices/{id}/remote-desktop-app", a.download)
	r("GET /api/v1/devices/{id}/remote-desktop-app", a.availability)
	r("GET /api/v1/devices/{id}/remote-desktop-app/sessions", a.list)
	r("DELETE /api/v1/remote-desktop-app/sessions/{sessionId}", a.end)
	r("GET /api/v1/remote-desktop-app/settings", a.getSettings)
	r("PUT /api/v1/remote-desktop-app/settings", a.putSettings)
	r("GET /api/v1/organizations/{orgId}/remote-desktop-app/settings", a.getOrgSettings)
	r("PUT /api/v1/organizations/{orgId}/remote-desktop-app/settings", a.putOrgSettings)
}

// download answers the file for a computer's own remote desktop. The request has no body; the answer is never cached and holds
// the one-time token inside the file, so it is a POST and is written once.
func (a *API) download(w http.ResponseWriter, r *http.Request) error {
	device, err := httpapi.PathUUID(r, "id")
	if err != nil {
		return err
	}
	id := httpapi.IdentityFrom(r.Context())
	if id == nil || id.Session == nil {
		return apperr.Forbidden() // a session, not an API key: the token is bound to it
	}
	if err := a.stepUp.StepUp(r); err != nil {
		return err
	}
	res, err := a.svc.OpenNative(r.Context(), httpapi.Caller(r), relay.NativeInput{Host: device, Kind: hvaccess.KindDeviceRDP, WebSession: id.Session.ID})
	if err != nil {
		return err
	}
	return WriteNative(w, res)
}

// WriteNative writes a download's answer: JSON that is never cached, with the one-time password (when there is one) in it once.
// The bytes and the password are zeroed after the write. The relay's route for a VM's native session uses it too.
func WriteNative(w http.ResponseWriter, res *relay.NativeResult) error {
	body, err := res.Encode()
	res.Zero()
	if err != nil {
		return err
	}
	h := w.Header()
	h.Set("Content-Type", "application/json; charset=utf-8")
	h.Set("Cache-Control", "no-store")
	h.Set("Pragma", "no-cache")
	w.WriteHeader(http.StatusCreated)
	_, _ = w.Write(body) //nolint:gosec // G705: a JSON answer of type application/json, never rendered as HTML
	clear(body)
	return nil
}

func (a *API) availability(w http.ResponseWriter, r *http.Request) error {
	device, err := httpapi.PathUUID(r, "id")
	if err != nil {
		return err
	}
	av, err := a.svc.DeviceAvailability(r.Context(), httpapi.Caller(r), device)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, av)
	return nil
}

func (a *API) list(w http.ResponseWriter, r *http.Request) error {
	device, err := httpapi.PathUUID(r, "id")
	if err != nil {
		return err
	}
	items, err := a.svc.ListDevice(r.Context(), httpapi.Caller(r), device, sessionsLimit)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"items": items})
	return nil
}

func (a *API) end(w http.ResponseWriter, r *http.Request) error {
	sid, err := httpapi.PathUUID(r, "sessionId")
	if err != nil {
		return err
	}
	if err := a.svc.EndDevice(r.Context(), httpapi.Caller(r), sid); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) getSettings(w http.ResponseWriter, r *http.Request) error {
	if err := httpapi.Caller(r).RequireGlobal(rbac.PermSettingsManage); err != nil {
		return err
	}
	st, err := a.svc.NativeSettings(r.Context())
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, st)
	return nil
}

func (a *API) putSettings(w http.ResponseWriter, r *http.Request) error {
	var in relay.NativeSettings
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.stepUp.StepUp(r); err != nil {
		return err
	}
	st, err := a.svc.SetNativeSettings(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, st)
	return nil
}

func (a *API) getOrgSettings(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathUUID(r, "orgId")
	if err != nil {
		return err
	}
	set, err := a.svc.OrgNativeFor(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, set)
	return nil
}

func (a *API) putOrgSettings(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathUUID(r, "orgId")
	if err != nil {
		return err
	}
	var in relay.OrgNative
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.stepUp.StepUp(r); err != nil {
		return err
	}
	if err := a.svc.SetOrgNative(r.Context(), httpapi.Caller(r), org, in); err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, in)
	return nil
}

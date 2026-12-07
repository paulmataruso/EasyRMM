package hypervapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv"
)

// GuestsAPI serves the links between a host's virtual machines and EasyRMM computers (ADR-0099 section 7). A link is always
// proposed by the server and decided by a person here.
type GuestsAPI struct {
	svc    *hyperv.Guests
	stepUp StepUp
}

// NewGuests builds the API.
func NewGuests(svc *hyperv.Guests, stepUp StepUp) *GuestsAPI {
	return &GuestsAPI{svc: svc, stepUp: stepUp}
}

// Register mounts the routes. Every route requires a fully signed-in session; the service checks the rights.
func (a *GuestsAPI) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/hyperv/hosts/{deviceId}/guests", a.forHost)
	r("POST /api/v1/hyperv/hosts/{deviceId}/vms/{vmId}/guest-link", a.decide)
	r("GET /api/v1/devices/{id}/hyperv/guest-link", a.forGuest)
	r("GET /api/v1/organizations/{orgId}/hyperv/vms", a.forOrganization)
}

func (a *GuestsAPI) forHost(w http.ResponseWriter, r *http.Request) error {
	host, err := httpapi.PathUUID(r, "deviceId")
	if err != nil {
		return err
	}
	items, err := a.svc.ForHost(r.Context(), httpapi.Caller(r), host)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"items": items})
	return nil
}

// decide records Link, Not this device or Unlink. A link needs a step-up; the other two only lower what the VM may reach.
func (a *GuestsAPI) decide(w http.ResponseWriter, r *http.Request) error {
	host, err := httpapi.PathUUID(r, "deviceId")
	if err != nil {
		return err
	}
	var in struct {
		Decision      string    `json:"decision"`
		GuestDeviceID uuid.UUID `json:"guestDeviceId"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.svc.Decide(r.Context(), httpapi.Caller(r), host, r.PathValue("vmId"), in.Decision, in.GuestDeviceID, func() error { return a.stepUp.StepUp(r) }); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *GuestsAPI) forGuest(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	side, err := a.svc.ForGuest(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, side)
	return nil
}

func (a *GuestsAPI) forOrganization(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathUUID(r, "orgId")
	if err != nil {
		return err
	}
	var site *uuid.UUID
	if s := r.URL.Query().Get("siteId"); s != "" {
		id, err := uuid.Parse(s)
		if err != nil {
			return apperr.Invalid("siteId", "That is not a site ID.")
		}
		site = &id
	}
	page, err := a.svc.ForOrganization(r.Context(), httpapi.Caller(r), org, site)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, page)
	return nil
}

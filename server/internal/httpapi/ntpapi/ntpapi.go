// Package ntpapi exposes the fleet's time to the console (ADR-0086, amendment 1): the NTP policies, the fleet view, the
// bulk apply and read, and the time page of one computer.
package ntpapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/ntpfleet"
)

// API serves the routes.
type API struct{ svc *ntpfleet.Service }

// New builds the API.
func New(svc *ntpfleet.Service) *API { return &API{svc: svc} }

// Register mounts the routes.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/ntp/policies", a.listPolicies)
	r("POST /api/v1/ntp/policies", a.createPolicy)
	r("PATCH /api/v1/ntp/policies/{id}", a.updatePolicy)
	r("DELETE /api/v1/ntp/policies/{id}", a.deletePolicy)
	r("GET /api/v1/ntp/fleet", a.fleet)
	r("POST /api/v1/ntp/apply", a.apply)
	r("POST /api/v1/ntp/read", a.read)
	r("GET /api/v1/devices/{id}/time", a.device)
	r("POST /api/v1/devices/{id}/time/read", a.readLinux)
	r("POST /api/v1/devices/{id}/time/linux", a.setLinux)
}

func (a *API) listPolicies(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.QueryID(r, "organizationId")
	if err != nil {
		return err
	}
	list, err := a.svc.ListPolicies(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"items": list})
	return nil
}

func (a *API) createPolicy(w http.ResponseWriter, r *http.Request) error {
	var in ntpfleet.PolicyInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	p, err := a.svc.CreatePolicy(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, p)
	return nil
}

func (a *API) updatePolicy(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in ntpfleet.PolicyInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	p, err := a.svc.UpdatePolicy(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, p)
	return nil
}

func (a *API) deletePolicy(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeletePolicy(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func queryScope(r *http.Request) (sc ntpfleet.Scope, err error) {
	if sc.OrganizationID, err = httpapi.QueryID(r, "organizationId"); err != nil {
		return sc, err
	}
	if sc.SiteID, err = httpapi.QueryID(r, "siteId"); err != nil {
		return sc, err
	}
	sc.GroupID, err = httpapi.QueryID(r, "groupId")
	return sc, err
}

func (a *API) fleet(w http.ResponseWriter, r *http.Request) error {
	sc, err := queryScope(r)
	if err != nil {
		return err
	}
	f, err := a.svc.Fleet(r.Context(), httpapi.Caller(r), sc)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, f)
	return nil
}

// scopeBody names the computers a bulk call is for.
type scopeBody struct {
	OrganizationID uuid.UUID `json:"organizationId"`
	SiteID         uuid.UUID `json:"siteId"`
	GroupID        uuid.UUID `json:"groupId"`
	DeviceID       uuid.UUID `json:"deviceId"`
}

func (b scopeBody) scope() ntpfleet.Scope {
	return ntpfleet.Scope{OrganizationID: b.OrganizationID, SiteID: b.SiteID, GroupID: b.GroupID, DeviceID: b.DeviceID}
}

func (a *API) apply(w http.ResponseWriter, r *http.Request) error {
	var b scopeBody
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	res, err := a.svc.Apply(r.Context(), httpapi.Caller(r), b.scope())
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, res)
	return nil
}

func (a *API) read(w http.ResponseWriter, r *http.Request) error {
	var b scopeBody
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	res, err := a.svc.Read(r.Context(), httpapi.Caller(r), b.scope())
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, res)
	return nil
}

func (a *API) device(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	d, err := a.svc.Device(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, d)
	return nil
}

func (a *API) readLinux(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	j, err := a.svc.ReadLinux(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, j)
	return nil
}

type linuxBody struct {
	NTPServers string `json:"ntpServers"`
	Timezone   string `json:"timezone"`
}

func (a *API) setLinux(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var b linuxBody
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	j, err := a.svc.SetLinux(r.Context(), httpapi.Caller(r), id, b.NTPServers, b.Timezone)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, j)
	return nil
}

// Package auditfwdapi exposes the list of syslog destinations (ADR-0023,
// ADR-0060): the platform's, which belong to super administrators, and an
// organization's own, which its administrators manage.
package auditfwdapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/auditfwd"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// API serves the syslog destination routes.
type API struct{ svc *auditfwd.Service }

// New builds the API.
func New(svc *auditfwd.Service) *API { return &API{svc: svc} }

// Register mounts the routes. The platform's need settings.manage everywhere:
// a destination can carry every tenant's records. An organization's own need
// org.manage in that organization, and carry only its device logs.
func (a *API) Register(mux *http.ServeMux) {
	plat := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(func(w http.ResponseWriter, r *http.Request) error {
			if !httpapi.Can(r, rbac.PermSettingsManage, rbac.Resource{}) {
				return apperr.Forbidden()
			}
			return h(w, r)
		})))
	}
	plat("GET /api/v1/syslog-destinations", a.list)
	plat("POST /api/v1/syslog-destinations", a.create)
	plat("POST /api/v1/syslog-destinations/test", a.test)
	plat("GET /api/v1/syslog-destinations/organization-owned", a.listOrganizationOwned)
	plat("GET /api/v1/syslog-destinations/{id}", a.get)
	plat("PUT /api/v1/syslog-destinations/{id}", a.put)
	plat("DELETE /api/v1/syslog-destinations/{id}", a.del)
	plat("POST /api/v1/syslog-destinations/{id}/approve-private", a.approve)
	plat("GET /api/v1/syslog-destinations/{id}/deliveries", func(w http.ResponseWriter, r *http.Request) error {
		return a.deliveries(w, r, platform)
	})

	org := func(pattern string, h func(http.ResponseWriter, *http.Request, auditfwd.Owner) error) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(func(w http.ResponseWriter, r *http.Request) error {
			id, err := httpapi.PathUUID(r, "org")
			if err != nil {
				return err
			}
			if !httpapi.Can(r, rbac.PermOrgManage, rbac.Org(id)) {
				return apperr.Forbidden()
			}
			return h(w, r, auditfwd.Owner{Organization: id})
		})))
	}
	org("GET /api/v1/organizations/{org}/syslog-destinations", a.listOwned)
	org("POST /api/v1/organizations/{org}/syslog-destinations", a.createOwned)
	org("POST /api/v1/organizations/{org}/syslog-destinations/test", a.testOwned)
	org("GET /api/v1/organizations/{org}/syslog-destinations/{id}", a.getOwned)
	org("PUT /api/v1/organizations/{org}/syslog-destinations/{id}", a.putOwned)
	org("DELETE /api/v1/organizations/{org}/syslog-destinations/{id}", a.delOwned)
	org("GET /api/v1/organizations/{org}/syslog-destinations/{id}/deliveries", a.deliveries)
}

var platform = auditfwd.Owner{}

func (a *API) list(w http.ResponseWriter, r *http.Request) error { return a.listFor(w, r, platform) }

func (a *API) listFor(w http.ResponseWriter, r *http.Request, o auditfwd.Owner) error {
	items, err := a.svc.List(r.Context(), o)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[auditfwd.Settings]{Items: items})
	return nil
}

func (a *API) listOwned(w http.ResponseWriter, r *http.Request, o auditfwd.Owner) error {
	return a.listFor(w, r, o)
}

func (a *API) listOrganizationOwned(w http.ResponseWriter, r *http.Request) error {
	items, err := a.svc.ListOrganizationOwned(r.Context())
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[auditfwd.Settings]{Items: items})
	return nil
}

func (a *API) get(w http.ResponseWriter, r *http.Request) error { return a.getFor(w, r, platform) }

func (a *API) getOwned(w http.ResponseWriter, r *http.Request, o auditfwd.Owner) error {
	return a.getFor(w, r, o)
}

func (a *API) getFor(w http.ResponseWriter, r *http.Request, o auditfwd.Owner) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	s, err := a.svc.Get(r.Context(), o, id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, s)
	return nil
}

func (a *API) create(w http.ResponseWriter, r *http.Request) error {
	return a.createFor(w, r, platform)
}

func (a *API) createOwned(w http.ResponseWriter, r *http.Request, o auditfwd.Owner) error {
	return a.createFor(w, r, o)
}

func (a *API) createFor(w http.ResponseWriter, r *http.Request, o auditfwd.Owner) error {
	var in auditfwd.Input
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	s, err := a.svc.Create(r.Context(), httpapi.Actor(r), o, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, s)
	return nil
}

func (a *API) put(w http.ResponseWriter, r *http.Request) error { return a.putFor(w, r, platform) }

func (a *API) putOwned(w http.ResponseWriter, r *http.Request, o auditfwd.Owner) error {
	return a.putFor(w, r, o)
}

func (a *API) putFor(w http.ResponseWriter, r *http.Request, o auditfwd.Owner) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in auditfwd.Input
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	s, err := a.svc.Update(r.Context(), httpapi.Actor(r), o, id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, s)
	return nil
}

func (a *API) del(w http.ResponseWriter, r *http.Request) error { return a.delFor(w, r, platform) }

func (a *API) delOwned(w http.ResponseWriter, r *http.Request, o auditfwd.Owner) error {
	return a.delFor(w, r, o)
}

func (a *API) delFor(w http.ResponseWriter, r *http.Request, o auditfwd.Owner) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.Delete(r.Context(), httpapi.Actor(r), o, id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// testInput is the settings to test: those of a destination, and the ID of a
// saved one whose stored key a blank key means.
type testInput struct {
	auditfwd.Input
	ID uuid.UUID `json:"id"`
}

func (a *API) test(w http.ResponseWriter, r *http.Request) error { return a.testFor(w, r, platform) }

func (a *API) testOwned(w http.ResponseWriter, r *http.Request, o auditfwd.Owner) error {
	return a.testFor(w, r, o)
}

func (a *API) testFor(w http.ResponseWriter, r *http.Request, o auditfwd.Owner) error {
	var in testInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	res, err := a.svc.Test(r.Context(), httpapi.Actor(r), o, in.ID, in.Input)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}

func (a *API) approve(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Approved bool `json:"approved"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	s, err := a.svc.Approve(r.Context(), httpapi.Actor(r), id, in.Approved)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, s)
	return nil
}

// deliveries lists the destination's recent attempts, newest first.
func (a *API) deliveries(w http.ResponseWriter, r *http.Request, o auditfwd.Owner) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.Deliveries(r.Context(), o, id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[auditfwd.Delivery]{Items: items})
	return nil
}

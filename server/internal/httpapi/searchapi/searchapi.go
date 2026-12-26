// Package searchapi serves the universal search (ADR-0141).
package searchapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/search"
)

// API is the search route.
type API struct{ svc *search.Service }

// New returns the API over svc.
func New(svc *search.Service) *API { return &API{svc: svc} }

// Register adds the route. A search is not audited: it shows names only.
func (a *API) Register(mux *http.ServeMux) {
	mux.Handle("GET /api/v1/search/all", httpapi.RequireActive(httpapi.Handle(a.search)))
}

func (a *API) search(w http.ResponseWriter, r *http.Request) error {
	in := search.Query{Q: r.URL.Query().Get("q")}
	for name, to := range map[string]*uuid.UUID{"organizationId": &in.OrganizationID, "siteId": &in.SiteID, "groupId": &in.GroupID, "deviceId": &in.DeviceID} {
		id, err := httpapi.QueryID(r, name)
		if err != nil {
			return err
		}
		*to = id
	}
	switch r.URL.Query().Get("only") {
	case "", "false":
	case "true":
		in.Only = true
	default:
		return apperr.Invalid("only", "Use true or false.")
	}
	res, err := a.svc.Search(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "private, no-store")
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}

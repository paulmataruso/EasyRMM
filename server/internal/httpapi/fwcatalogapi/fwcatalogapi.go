// Package fwcatalogapi serves the firewall rule library to the console
// (ADR-0101).
package fwcatalogapi

import (
	"net/http"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/fwcatalog"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// API serves the library.
type API struct{}

// New builds the API.
func New() *API { return &API{} }

// Register mounts the route. It requires a fully signed-in session; the
// library is the same for everyone and holds no data about any computer.
func (a *API) Register(mux *http.ServeMux) {
	mux.Handle("GET /api/v1/firewall/library", httpapi.RequireActive(httpapi.Handle(a.list)))
}

// list answers with every entry, or with the entries of one platform
// (?platform=linux or windows).
func (a *API) list(w http.ResponseWriter, r *http.Request) error {
	items := fwcatalog.List()
	switch p := r.URL.Query().Get("platform"); p {
	case "":
	case fwcatalog.Linux, fwcatalog.Windows:
		items = fwcatalog.ForPlatform(p)
	default:
		return apperr.Invalid("platform", "Choose linux or windows.")
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[fwcatalog.Entry]{Items: items})
	return nil
}

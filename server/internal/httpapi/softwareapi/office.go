package softwareapi

import (
	"net/http"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// UseOfficeOptions replaces the source of the Office options. WP-O1 passes
// the release-feed cache; until then the embedded fallback (channels,
// products and languages, no builds) is served.
func (a *API) UseOfficeOptions(fn func() office.Options) { a.officeOptions = fn }

// officeOptionsHandler serves GET /api/v1/software/office/options (ADR-0105
// section 3.1). It needs software.view somewhere, takes no parameters, reads
// no tenant data and makes no outbound call.
func (a *API) officeOptionsHandler(w http.ResponseWriter, r *http.Request) error {
	if !httpapi.Caller(r).CanAnywhere(rbac.PermSoftwareView) {
		return apperr.Forbidden()
	}
	if len(r.URL.Query()) > 0 {
		return apperr.Invalid("query", "This request takes no parameters.")
	}
	fn := a.officeOptions
	if fn == nil {
		fn = func() office.Options { return office.BuildOptions(nil) }
	}
	httpapi.WriteJSON(w, http.StatusOK, fn())
	return nil
}

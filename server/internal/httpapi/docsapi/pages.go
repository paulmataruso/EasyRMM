package docsapi

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"strings"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

func (a *API) registerPages(r func(string, httpapi.HandlerFunc)) {
	r("GET /api/v1/pages", a.listPages)
	r("POST /api/v1/pages", a.createPage)
	r("GET /api/v1/pages/{id}", a.getPage)
	r("PATCH /api/v1/pages/{id}", a.updatePage)
	r("DELETE /api/v1/pages/{id}", a.deletePage)
	r("POST /api/v1/pages/{id}/restore", a.restorePage)
	r("POST /api/v1/pages/{id}/move", a.movePage)
	r("GET /api/v1/pages/{id}/links", a.getPageLinks)
	r("PUT /api/v1/pages/{id}/links", a.setPageLinks)
	r("GET /api/v1/assets/{id}/pages", a.assetPages)
	r("GET /api/v1/pages/{id}/revisions", a.listRevisions)
	r("GET /api/v1/pages/{id}/revisions/{number}", a.getRevision)
	r("POST /api/v1/pages/{id}/revisions/{number}/restore", a.restoreRevision)
	r("POST /api/v1/pages/{id}/revisions/{number}/redact", a.redactRevision)
	r("DELETE /api/v1/organizations/{id}/pages/trash", a.emptyPageTrash)
	r("POST /api/v1/organizations/{id}/pages/redact-history", a.redactHistory)
	r("GET /api/v1/organizations/{id}/documentation/export", a.export)
	r("GET /api/v1/search", a.search)
}

func pageSubject(r *http.Request) (string, uuid.UUID, error) {
	return docs.ParsePageSubject(r.URL.Query().Get("subject"))
}

func (a *API) listPages(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := pageSubject(r)
	if err != nil {
		return err
	}
	trash := false
	switch r.URL.Query().Get("deleted") {
	case "", "false":
	case "true":
		trash = true
	default:
		return apperr.Invalid("deleted", "Use true or false.")
	}
	items, err := a.svc.ListPages(r.Context(), httpapi.Caller(r), kind, id, trash)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[docs.Page]{Items: items})
	return nil
}

func (a *API) createPage(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := pageSubject(r)
	if err != nil {
		return err
	}
	var in docs.PageInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.CreatePage(r.Context(), httpapi.Caller(r), kind, id, in)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "private, no-store")
	httpapi.WriteJSON(w, http.StatusCreated, x)
	return nil
}

func (a *API) getPage(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	x, err := a.svc.ReadPage(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "private, no-store")
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) updatePage(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in docs.PagePatch
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.UpdatePage(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "private, no-store")
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) deletePage(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeletePage(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) restorePage(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.RestorePage(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) movePage(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		SiteID *uuid.UUID `json:"siteId"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.MovePage(r.Context(), httpapi.Caller(r), id, in.SiteID)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func revisionNumber(r *http.Request) (int, error) {
	n, err := strconv.Atoi(r.PathValue("number"))
	if err != nil || n < 1 {
		return 0, apperr.NotFound()
	}
	return n, nil
}

func (a *API) listRevisions(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.ListRevisions(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[docs.Revision]{Items: items})
	return nil
}

func (a *API) getRevision(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	n, err := revisionNumber(r)
	if err != nil {
		return err
	}
	x, err := a.svc.GetRevision(r.Context(), httpapi.Caller(r), id, n)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "private, no-store")
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) restoreRevision(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	n, err := revisionNumber(r)
	if err != nil {
		return err
	}
	var in struct {
		BaseVersion int `json:"baseVersion"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.RestoreRevision(r.Context(), httpapi.Caller(r), id, n, in.BaseVersion)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) redactRevision(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	n, err := revisionNumber(r)
	if err != nil {
		return err
	}
	var in struct {
		Reason string `json:"reason"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.svc.RedactRevision(r.Context(), httpapi.Caller(r), id, n, in.Reason); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) emptyPageTrash(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	n, err := a.svc.EmptyPageTrash(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]int{"deleted": n})
	return nil
}

func (a *API) redactHistory(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Pages  []uuid.UUID `json:"pages"`
		All    bool        `json:"all"`
		Reason string      `json:"reason"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	n, err := a.svc.RedactHistory(r.Context(), httpapi.Caller(r), org, in.Pages, in.All, in.Reason)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]int{"redacted": n})
	return nil
}

func (a *API) search(w http.ResponseWriter, r *http.Request) error {
	q := r.URL.Query()
	in := docs.SearchQuery{Q: q.Get("q")}
	org, err := httpapi.QueryID(r, "organizationId")
	if err != nil {
		return err
	}
	if org != uuid.Nil {
		in.OrgID = &org
	}
	site, err := httpapi.QueryID(r, "siteId")
	if err != nil {
		return err
	}
	if site != uuid.Nil {
		in.SiteID = &site
	}
	off, err := httpapi.QueryCount(r, "offset", 0, 0, 5000)
	if err != nil {
		return err
	}
	in.Offset = off
	res, err := a.svc.Search(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "private, no-store")
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}

// lazyZip sends the export's headers with its first byte, so that a refusal
// before then is an ordinary error answer.
type lazyZip struct {
	w    http.ResponseWriter
	name string
	sent bool
}

func (l *lazyZip) Write(p []byte) (int, error) {
	if !l.sent {
		l.sent = true
		h := l.w.Header()
		h.Set("Content-Type", "application/zip")
		h.Set("Content-Disposition", `attachment; filename="`+l.name+`.zip"`)
		h.Set("X-Content-Type-Options", "nosniff")
		h.Set("Cache-Control", "private, no-store")
		l.w.WriteHeader(http.StatusOK)
	}
	return flushWriter{l.w}.Write(p)
}

func (a *API) export(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	lw := &lazyZip{w: w, name: "documentation-" + strings.ToLower(org.String()[:8])}
	if _, err := a.svc.Export(r.Context(), httpapi.Caller(r), org, lw); err != nil {
		if !lw.sent {
			return err
		}
		if errors.Is(err, context.Canceled) {
			return nil
		}
		panic(http.ErrAbortHandler)
	}
	return nil
}

func (a *API) getPageLinks(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.PageAssets(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"assets": items})
	return nil
}

// setPageLinks makes a page's links exactly the assets in the body.
func (a *API) setPageLinks(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Assets []uuid.UUID `json:"assets"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	items, err := a.svc.SetPageAssets(r.Context(), httpapi.Caller(r), id, in.Assets)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"assets": items})
	return nil
}

// assetPages lists the pages that link to an asset.
func (a *API) assetPages(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.AssetPages(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[docs.Page]{Items: items})
	return nil
}

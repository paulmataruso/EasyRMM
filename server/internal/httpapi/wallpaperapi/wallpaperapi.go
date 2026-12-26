// Package wallpaperapi serves the session wallpaper's designs, their pictures
// and the organizations' choices (ADR-0142).
package wallpaperapi

import (
	"io"
	"net/http"
	"strconv"

	"github.com/paulmataruso/easyrmm/internal/wallpaperdesign"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/wallpaper"
)

// API serves the routes.
type API struct{ svc *wallpaper.Service }

// New builds the API.
func New(svc *wallpaper.Service) *API { return &API{svc: svc} }

// Register mounts the routes. Every route requires a fully signed-in session.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/wallpaper", a.overview)
	r("POST /api/v1/wallpaper/designs", a.create)
	r("GET /api/v1/wallpaper/designs/{id}", a.get)
	r("PUT /api/v1/wallpaper/designs/{id}", a.update)
	r("DELETE /api/v1/wallpaper/designs/{id}", a.remove)
	r("POST /api/v1/wallpaper/designs/{id}/assets", a.upload)
	r("GET /api/v1/wallpaper/designs/{id}/assets/{sha}", a.picture)
	r("POST /api/v1/wallpaper/designs/{id}/preview", a.preview)
	r("PUT /api/v1/wallpaper/default", a.setDefault)
	r("GET /api/v1/wallpaper/organizations/{id}", a.current)
	r("PUT /api/v1/wallpaper/organizations/{id}", a.assign)
	// The fonts the agent draws with, so that the editor lays text out as
	// the device will.
	r("GET /api/v1/wallpaper/fonts/{name}", a.font)
}

func (a *API) overview(w http.ResponseWriter, r *http.Request) error {
	out, err := a.svc.Overview(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) get(w http.ResponseWriter, r *http.Request) error {
	out, err := a.svc.Get(r.Context(), httpapi.Caller(r), r.PathValue("id"))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) create(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		Name   string `json:"name"`
		CopyOf string `json:"copyOf"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.Create(r.Context(), httpapi.Caller(r), in.Name, in.CopyOf)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, out)
	return nil
}

func (a *API) update(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Name     string                  `json:"name"`
		Document *wallpaperdesign.Design `json:"document"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.Update(r.Context(), httpapi.Caller(r), id, in.Name, in.Document)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) remove(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.Delete(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// upload takes the file as the request's body.
func (a *API) upload(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, wallpaper.MaxUpload+1))
	if err != nil {
		return apperr.Invalid("file", "The picture must be 8 MB or smaller.")
	}
	out, err := a.svc.Upload(r.Context(), httpapi.Caller(r), id, body)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, out)
	return nil
}

func (a *API) picture(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	p, err := a.svc.Picture(r.Context(), httpapi.Caller(r), id, r.PathValue("sha"))
	if err != nil {
		return err
	}
	w.Header().Set("Content-Type", p.ContentType)
	w.Header().Set("Content-Length", strconv.Itoa(len(p.Data)))
	w.Header().Set("Content-Security-Policy", "default-src 'none'; sandbox")
	w.Header().Set("Cache-Control", "private, max-age=86400, immutable")
	_, _ = w.Write(p.Data) //nolint:gosec // a picture the server encoded itself, with nosniff
	return nil
}

func (a *API) preview(w http.ResponseWriter, r *http.Request) error {
	var in wallpaper.PreviewInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	out, err := a.svc.Preview(r.Context(), httpapi.Caller(r), r.PathValue("id"), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) setDefault(w http.ResponseWriter, r *http.Request) error {
	var in struct {
		Design string `json:"design"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.svc.SetDefault(r.Context(), httpapi.Caller(r), in.Design); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) current(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.Current(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) assign(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in wallpaper.Assignment
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.svc.Assign(r.Context(), httpapi.Caller(r), id, in); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// font serves a Go font (BSD licence).
func (a *API) font(w http.ResponseWriter, r *http.Request) error {
	b := wallpaperdesign.Font(r.PathValue("name"))
	if b == nil {
		return apperr.NotFound()
	}
	w.Header().Set("Content-Type", "font/ttf")
	w.Header().Set("Content-Length", strconv.Itoa(len(b)))
	w.Header().Set("Cache-Control", "public, max-age=604800")
	_, _ = w.Write(b) //nolint:gosec // a font compiled into the server
	return nil
}

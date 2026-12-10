// Package sshkeysapi serves an organization's SSH key library (ADR-0102).
package sshkeysapi

import (
	"context"
	"net/http"
	"strconv"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/sshkeys"
)

// Library is what the routes need of the library service.
type Library interface {
	List(ctx context.Context, c access.Caller, org uuid.UUID) ([]sshkeys.Key, error)
	Generate(ctx context.Context, c access.Caller, org uuid.UUID, in sshkeys.GenerateInput) (*sshkeys.Key, error)
	Import(ctx context.Context, c access.Caller, org uuid.UUID, in sshkeys.ImportInput) (*sshkeys.Key, error)
	Rename(ctx context.Context, c access.Caller, id uuid.UUID, name string) (*sshkeys.Key, error)
	Delete(ctx context.Context, c access.Caller, id uuid.UUID, confirm string) error
	Reveal(ctx context.Context, c access.Caller, id uuid.UUID, in sshkeys.RevealInput) (*sshkeys.Revealed, error)
	Deploy(ctx context.Context, c access.Caller, id uuid.UUID, in sshkeys.DeployInput) (uuid.UUID, error)
}

// API serves the routes.
type API struct{ svc Library }

// New builds the API.
func New(svc Library) *API { return &API{svc: svc} }

// Showing and downloading a private key, deleting a key and adding a key to a computer need step-up too
// Showing and downloading a private key and deleting a key need step-up too
// (the service asks).
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/organizations/{id}/ssh-keys", a.list)
	r("POST /api/v1/organizations/{id}/ssh-keys", a.generate)
	r("POST /api/v1/organizations/{id}/ssh-keys/import", a.importKey)
	r("PATCH /api/v1/ssh-keys/{id}", a.rename)
	r("POST /api/v1/ssh-keys/{id}/delete", a.remove)
	r("POST /api/v1/ssh-keys/{id}/reveal", a.reveal(false))
	r("POST /api/v1/ssh-keys/{id}/download", a.reveal(true))
	r("POST /api/v1/ssh-keys/{id}/deploy", a.deploy)
}

func (a *API) list(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	keys, err := a.svc.List(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"keys": keys})
	return nil
}

func (a *API) generate(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in sshkeys.GenerateInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	k, err := a.svc.Generate(r.Context(), httpapi.Caller(r), org, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, k)
	return nil
}

func (a *API) importKey(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in sshkeys.ImportInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	k, err := a.svc.Import(r.Context(), httpapi.Caller(r), org, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, k)
	return nil
}

func (a *API) rename(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Name string `json:"name"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	k, err := a.svc.Rename(r.Context(), httpapi.Caller(r), id, in.Name)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, k)
	return nil
}

func (a *API) remove(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Confirm string `json:"confirm"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.svc.Delete(r.Context(), httpapi.Caller(r), id, in.Confirm); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// reveal answers with the private key: as JSON text to show, or as a file.
// The key is written by hand into a buffer that is zeroed afterward, so that
// no JSON encoder's pooled buffer holds it, and the answer is never cached.
func (a *API) reveal(download bool) httpapi.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) error {
		id, err := httpapi.PathID(r)
		if err != nil {
			return err
		}
		var in sshkeys.RevealInput
		if err := httpapi.DecodeJSON(w, r, &in); err != nil {
			return err
		}
		in.Download = download
		res, err := a.svc.Reveal(r.Context(), httpapi.Caller(r), id, in)
		if err != nil {
			return err
		}
		defer res.Wipe()
		if !utf8.Valid(res.Secret) {
			return errNotText // never says what it was
		}
		h := w.Header()
		h.Set("Cache-Control", "no-store")
		h.Set("Pragma", "no-cache")
		h.Set("X-Content-Type-Options", "nosniff")
		if download {
			h.Set("Content-Type", "application/octet-stream")
			h.Set("Content-Disposition", `attachment; filename="`+res.Filename+`"`)
			h.Set("Content-Length", strconv.Itoa(len(res.Secret)))
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(res.Secret) //nolint:gosec // the key the person asked for, sent as a download
			return nil
		}
		out := make([]byte, 0, len(res.Secret)*2+32)
		defer func() { clear(out[:cap(out)]) }()
		out = append(out, `{"privateKey":`...)
		out = appendJSONString(out, res.Secret)
		out = append(out, '}', '\n')
		h.Set("Content-Type", "application/json; charset=utf-8")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(out) //nolint:gosec // a JSON string, escaped below
		return nil
	}
}

func (a *API) deploy(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in sshkeys.DeployInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	job, err := a.svc.Deploy(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]any{"jobId": job})
	return nil
}

package docsapi

import (
	"net/http"

	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// registerReferences mounts the routes of password manager references
// (ADR-0066, slice 1): where a secret is kept, never the secret.
func (a *API) registerReferences(r func(string, httpapi.HandlerFunc)) {
	r("GET /api/v1/credential-references", a.listReferences)
	r("POST /api/v1/credential-references", a.createReference)
	r("GET /api/v1/credential-references/{id}", a.getReference)
	r("PATCH /api/v1/credential-references/{id}", a.updateReference)
	r("DELETE /api/v1/credential-references/{id}", a.deleteReference)
}

func (a *API) listReferences(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := docs.ReferenceSubject(r.URL.Query().Get("subject"))
	if err != nil {
		return err
	}
	items, err := a.svc.ListReferences(r.Context(), httpapi.Caller(r), kind, id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[docs.Reference]{Items: items})
	return nil
}

func (a *API) createReference(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := docs.ReferenceSubject(r.URL.Query().Get("subject"))
	if err != nil {
		return err
	}
	var in docs.ReferenceInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.CreateReference(r.Context(), httpapi.Caller(r), kind, id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, x)
	return nil
}

func (a *API) getReference(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	x, err := a.svc.GetReference(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) updateReference(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var p docs.ReferencePatch
	if err := httpapi.DecodeJSON(w, r, &p); err != nil {
		return err
	}
	x, err := a.svc.UpdateReference(r.Context(), httpapi.Caller(r), id, p)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) deleteReference(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteReference(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

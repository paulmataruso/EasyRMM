package docsapi

import (
	"errors"
	"io"
	"net/http"
	"strings"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

func (a *API) registerCustomFields(r func(string, httpapi.HandlerFunc)) {
	r("GET /api/v1/custom-fields", a.listSharedFields)
	r("POST /api/v1/custom-fields", a.createSharedField)
	r("PUT /api/v1/custom-fields/{id}", a.updateField)
	r("DELETE /api/v1/custom-fields/{id}", a.deleteField)
	r("GET /api/v1/organizations/{id}/custom-fields", a.listFields)
	r("POST /api/v1/organizations/{id}/custom-fields", a.createOrgField)
	r("GET /api/v1/custom-field-values", a.getFieldValues)
	r("PUT /api/v1/custom-field-values", a.setFieldValues)

	r("POST /api/v1/organizations/{id}/contacts/import", a.importContacts)
	r("POST /api/v1/organizations/{id}/assets/import", a.importAssets)
	r("GET /api/v1/organizations/{id}/contacts/export", a.exportContacts)
	r("GET /api/v1/organizations/{id}/assets/export", a.exportAssets)
}

func (a *API) listSharedFields(w http.ResponseWriter, r *http.Request) error {
	items, err := a.svc.ListSharedFields(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[docs.FieldDef]{Items: items})
	return nil
}

func (a *API) listFields(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.ListFields(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[docs.FieldDef]{Items: items})
	return nil
}

func (a *API) createSharedField(w http.ResponseWriter, r *http.Request) error {
	return a.createField(w, r, nil)
}

func (a *API) createOrgField(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	return a.createField(w, r, &org)
}

func (a *API) createField(w http.ResponseWriter, r *http.Request, org *uuid.UUID) error {
	var in docs.FieldDefInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	d, err := a.svc.CreateField(r.Context(), httpapi.Caller(r), org, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, d)
	return nil
}

func (a *API) updateField(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in docs.FieldDefInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	d, err := a.svc.UpdateField(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, d)
	return nil
}

func (a *API) deleteField(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteField(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// valueSubject reads ?subject=organization:ID, site:ID, contact:ID or
// asset:ID.
func valueSubject(r *http.Request) (string, uuid.UUID, error) {
	k, v, ok := strings.Cut(r.URL.Query().Get("subject"), ":")
	id, err := uuid.Parse(v)
	if !ok || err != nil || (k != "organization" && k != "site" && k != "contact" && k != "asset") {
		return "", uuid.Nil, apperr.Invalid("subject", "Use organization:ID, site:ID, contact:ID or asset:ID.")
	}
	return k, id, nil
}

func (a *API) getFieldValues(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := valueSubject(r)
	if err != nil {
		return err
	}
	items, err := a.svc.GetFieldValues(r.Context(), httpapi.Caller(r), kind, id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[docs.FieldValue]{Items: items})
	return nil
}

func (a *API) setFieldValues(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := valueSubject(r)
	if err != nil {
		return err
	}
	var in struct {
		Values map[string]*string `json:"values"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	items, err := a.svc.SetFieldValues(r.Context(), httpapi.Caller(r), kind, id, in.Values)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[docs.FieldValue]{Items: items})
	return nil
}

// readCSV reads an import's body, at most 5 MiB.
func readCSV(w http.ResponseWriter, r *http.Request) ([]byte, bool, error) {
	dry := true
	switch r.URL.Query().Get("dryRun") {
	case "", "true":
	case "false":
		dry = false
	default:
		return nil, false, apperr.Invalid("dryRun", "Use true or false.")
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, docs.MaxImportBytes))
	if err != nil {
		var big *http.MaxBytesError
		if errors.As(err, &big) {
			return nil, false, &httpapi.Error{Status: http.StatusRequestEntityTooLarge, Code: "file_too_large", Message: "The file is larger than 5 MiB."}
		}
		return nil, false, apperr.Invalid("file", "The file could not be read.")
	}
	return body, dry, nil
}

func (a *API) importContacts(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	body, dry, err := readCSV(w, r)
	if err != nil {
		return err
	}
	res, err := a.svc.ImportContacts(r.Context(), httpapi.Caller(r), org, body, dry)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}

func (a *API) importAssets(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	body, dry, err := readCSV(w, r)
	if err != nil {
		return err
	}
	res, err := a.svc.ImportAssets(r.Context(), httpapi.Caller(r), org, body, dry)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}

func csvHeaders(w http.ResponseWriter, name string) {
	h := w.Header()
	h.Set("Content-Type", "text/csv; charset=utf-8")
	h.Set("Content-Disposition", `attachment; filename="`+name+`.csv"`)
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("Cache-Control", "private, no-store")
}

func (a *API) exportContacts(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var buf strings.Builder
	if err := a.svc.ExportContacts(r.Context(), httpapi.Caller(r), org, &buf); err != nil {
		return err
	}
	csvHeaders(w, "contacts")
	_, _ = io.WriteString(w, buf.String())
	return nil
}

func (a *API) exportAssets(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var buf strings.Builder
	if err := a.svc.ExportAssets(r.Context(), httpapi.Caller(r), org, &buf); err != nil {
		return err
	}
	csvHeaders(w, "assets")
	_, _ = io.WriteString(w, buf.String())
	return nil
}

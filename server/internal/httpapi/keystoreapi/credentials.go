package keystoreapi

import (
	"encoding/json"
	"errors"
	"mime"
	"net/http"
	"unicode/utf8"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// registerCredentials mounts the routes of stored credentials (ADR-0066,
// slice 7). The one route that returns a secret is a POST, since it writes
// a record, and answers with Cache-Control: no-store.
func (a *API) registerCredentials(r func(string, httpapi.HandlerFunc)) {
	r("GET /api/v1/credentials", a.listCredentials)
	r("POST /api/v1/credentials", a.createCredential)
	r("GET /api/v1/credentials/{id}", a.getCredential)
	r("PATCH /api/v1/credentials/{id}", a.updateCredential)
	r("DELETE /api/v1/credentials/{id}", a.deleteCredential)
	r("POST /api/v1/credentials/{id}/secret", a.revealCredential)
	a.registerADAccount(r)
}

func credentialSubject(r *http.Request) (string, uuid.UUID, error) {
	return keystore.CredentialSubject(r.URL.Query().Get("subject"))
}

func (a *API) listCredentials(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := credentialSubject(r)
	if err != nil {
		return err
	}
	items, err := a.svc.ListCredentialsWith(r.Context(), httpapi.Caller(r), kind, id, r.URL.Query().Get("hostKeys") == "1")
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, httpapi.List[keystore.Credential]{Items: items})
	return nil
}

func (a *API) createCredential(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := credentialSubject(r)
	if err != nil {
		return err
	}
	var in keystore.CredentialInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.CreateCredential(r.Context(), httpapi.Caller(r), kind, id, in)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusCreated, x)
	return nil
}

func (a *API) getCredential(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	x, err := a.svc.GetCredential(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) updateCredential(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in keystore.CredentialPatch
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	x, err := a.svc.UpdateCredential(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *API) deleteCredential(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.DeleteCredential(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// revealCredential releases a secret. It is written into a buffer by hand,
// which is zeroed after the response, so that the JSON encoder's pooled
// buffers never hold it.
func (a *API) revealCredential(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in keystore.RevealInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	res, err := a.svc.RevealCredential(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	defer res.Wipe()
	if !utf8.Valid(res.Secret) {
		return errors.New("keystoreapi: the secret is not text") // never says what it was
	}
	out := make([]byte, 0, len(res.Secret)+32)
	defer func() { clear(out[:cap(out)]) }()
	out = append(out, `{"secret":`...)
	out = appendJSONString(out, res.Secret)
	out = append(out, '}', '\n')
	h := w.Header()
	h.Set("Content-Type", "application/json; charset=utf-8")
	h.Set("Cache-Control", "no-store")
	h.Set("Pragma", "no-cache")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(out) //nolint:gosec // a JSON string, escaped below, in an API response
	return nil
}

const hexDigits = "0123456789abcdef"

// appendJSONString appends s as a JSON string. It escapes what JSON requires
// and the characters a browser could read as markup, so that the answer is
// the same wherever it is shown.
func appendJSONString(b, s []byte) []byte {
	b = append(b, '"')
	for _, c := range s {
		switch {
		case c == '"' || c == '\\':
			b = append(b, '\\', c)
		case c == '\n':
			b = append(b, '\\', 'n')
		case c == '\r':
			b = append(b, '\\', 'r')
		case c == '\t':
			b = append(b, '\\', 't')
		case c < 0x20 || c == '<' || c == '>' || c == '&' || c == 0x7f:
			b = append(b, '\\', 'u', '0', '0', hexDigits[c>>4], hexDigits[c&15])
		default:
			b = append(b, c)
		}
	}
	return append(b, '"')
}

// registerCredentialKeys mounts the organization's key rotation and the
// encrypted export and import of its credentials (ADR-0066, offboarding).
func (a *API) registerCredentialKeys(r func(string, httpapi.HandlerFunc)) {
	r("POST /api/v1/organizations/{id}/credentials/rotate-key", a.rotateCredentialKey)
	r("POST /api/v1/organizations/{id}/credentials/export", a.exportCredentials)
	r("POST /api/v1/organizations/{id}/credentials/import", a.importCredentials)
	r("GET /api/v1/organizations/{id}/credentials/export-requests", a.exportRequests)
	r("POST /api/v1/organizations/{id}/credentials/export-requests", a.requestExport)
	r("POST /api/v1/credential-export-requests/{id}/approve", a.decideExport(true))
	r("POST /api/v1/credential-export-requests/{id}/deny", a.decideExport(false))
}

func (a *API) rotateCredentialKey(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.RotateCredentialKey(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]bool{"rotating": true})
	return nil
}

type exportBody struct {
	Passphrase string `json:"passphrase"`
	// RequestID is the approved request an export under the two-person rule spends.
	RequestID uuid.UUID `json:"requestId"`
}

// exportCredentials answers the encrypted file as a download.
func (a *API) exportCredentials(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var b exportBody
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	file, err := a.svc.ExportCredentials(r.Context(), httpapi.Caller(r), id, b.Passphrase, b.RequestID)
	if err != nil {
		return err
	}
	out, err := json.Marshal(file)
	if err != nil {
		return err
	}
	w.Header().Set("Content-Type", "application/octet-stream")
	w.Header().Set("Content-Disposition", `attachment; filename="credentials-`+file.CreatedAt.Format("2006-01-02")+`.easyrmm-credentials"`)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(out)
	return nil
}

type importBody struct {
	Passphrase string               `json:"passphrase"`
	CheckOnly  bool                 `json:"checkOnly"`
	File       *keystore.ExportFile `json:"file"`
}

// importCredentials restores a file made by the export. The file is part of
// the body, so the body may be larger than other requests'.
func (a *API) importCredentials(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if mt, _, err := mime.ParseMediaType(r.Header.Get("Content-Type")); err != nil || mt != "application/json" {
		return &httpapi.Error{Status: http.StatusUnsupportedMediaType, Code: "unsupported_media_type", Message: "Send the request body as application/json."}
	}
	r.Body = http.MaxBytesReader(w, r.Body, keystore.MaxImportFile)
	var b importBody
	if err := json.NewDecoder(r.Body).Decode(&b); err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			return &httpapi.Error{Status: http.StatusRequestEntityTooLarge, Code: "body_too_large", Message: "The file is too large."}
		}
		return httpapi.BadRequest("The file is not a credential export.")
	}
	res, err := a.svc.ImportCredentials(r.Context(), httpapi.Caller(r), id, b.File, b.Passphrase, b.CheckOnly)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, res)
	return nil
}

func (a *API) exportRequests(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	needs, err := a.svc.ExportNeedsApproval(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	items, err := a.svc.CredentialExportRequests(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"needsApproval": needs, "items": items})
	return nil
}

func (a *API) requestExport(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var b struct {
		Reason string `json:"reason"`
	}
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	x, err := a.svc.RequestCredentialExport(r.Context(), httpapi.Caller(r), id, b.Reason)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, x)
	return nil
}

func (a *API) decideExport(approve bool) httpapi.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) error {
		id, err := httpapi.PathID(r)
		if err != nil {
			return err
		}
		x, err := a.svc.DecideCredentialExport(r.Context(), httpapi.Caller(r), id, approve)
		if err != nil {
			return err
		}
		httpapi.WriteJSON(w, http.StatusOK, x)
		return nil
	}
}

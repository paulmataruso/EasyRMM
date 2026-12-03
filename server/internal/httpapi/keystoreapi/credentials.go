package keystoreapi

import (
	"errors"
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
}

func credentialSubject(r *http.Request) (string, uuid.UUID, error) {
	return keystore.CredentialSubject(r.URL.Query().Get("subject"))
}

func (a *API) listCredentials(w http.ResponseWriter, r *http.Request) error {
	kind, id, err := credentialSubject(r)
	if err != nil {
		return err
	}
	items, err := a.svc.ListCredentials(r.Context(), httpapi.Caller(r), kind, id)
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

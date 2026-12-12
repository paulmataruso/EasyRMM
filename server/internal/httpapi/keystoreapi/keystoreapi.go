// Package keystoreapi exposes the keystore's state, the per-volume escrow state
// of a device and, from slice 2, the one route that returns a key (ADR-0081).
package keystoreapi

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strconv"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// API serves the routes.
type API struct{ svc *keystore.Service }

// New builds the API.
func New(svc *keystore.Service) *API { return &API{svc: svc} }

// Register mounts the routes. Every route requires a fully signed-in session.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	a.registerCredentials(r)
	a.registerCredentialKeys(r)
	r("GET /api/v1/devices/{id}/escrow", a.device)
	a.registerEncryption(r)
	r("GET /api/v1/keystore", a.status)
	r("POST /api/v1/devices/{id}/escrow/read", a.read)
	r("GET /api/v1/keystore/requests", a.requests)
	r("POST /api/v1/keystore/requests/{id}/approve", a.decide(true))
	r("POST /api/v1/keystore/requests/{id}/deny", a.decide(false))
	r("GET /api/v1/keystore/notices", a.notices)
	r("GET /api/v1/keystore/alerts", a.alerts)
	r("POST /api/v1/keystore/alerts/{id}/resolve", a.resolveAlert)
	r("GET /api/v1/organizations/{id}/keystore-readiness", a.readiness)
	r("GET /api/v1/organizations/{id}/keystore-settings", a.settings)
	r("PUT /api/v1/organizations/{id}/keystore-settings", a.setSettings)
	r("POST /api/v1/organizations/{id}/keystore/rotate-key", a.rotateKey)
	r("POST /api/v1/organizations/{id}/keystore/retired-keys/{keyId}/destroy", a.destroyRetiredKey)
	// Setting the keystore up and keeping it, from the console (ADR-0081,
	// amended 2026-11-30). The service asks for a step-up and audits each.
	r("POST /api/v1/keystore/init", a.setUp)
	r("POST /api/v1/keystore/passphrase", a.suggestPassphrase)
	r("POST /api/v1/keystore/unseal", a.unseal)
	r("POST /api/v1/keystore/verify-recovery", a.verifyRecovery)
	r("POST /api/v1/keystore/confirm-recovery", a.confirmRecovery)
	r("GET /api/v1/keystore/bundles/{version}", a.bundle)
	r("POST /api/v1/keystore/start-over", a.startOver)
	r("POST /api/v1/keystore/versions", a.newVersion)
	r("POST /api/v1/keystore/versions/{version}/destroy", a.destroyVersion)
	r("GET /api/v1/keystore/recovery-file", a.recoveryFile)
	r("POST /api/v1/keystore/restore", a.restore)
	r("POST /api/v1/keystore/restore-lost", a.restoreLost)
	r("POST /api/v1/keystore/change-protection", a.changeProtection)
	// Checking every escrowed key against the restored keystore, and asking
	// the devices whose key does not open to escrow it again (ADR-0081,
	// amended 2026-12-03).
	r("GET /api/v1/keystore/escrow-check", a.escrowCheck)
	r("POST /api/v1/keystore/escrow-check", a.recheck)
	r("POST /api/v1/keystore/escrow-check/escrow-again", a.escrowAgain)
}

// readiness says what the keystore can do for an organization's keys now.
func (a *API) readiness(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.ReadinessOf(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

// rotateKey makes a new escrow key for the organization and has the keystore
// move the records to it (ADR-0081 section 10).
func (a *API) rotateKey(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.RotateOrgKey(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	out, err := a.svc.SettingsOf(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, out)
	return nil
}

// destroyRetiredKey destroys a retired escrow key once nothing needs it.
func (a *API) destroyRetiredKey(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	keyID, err := uuid.Parse(r.PathValue("keyId"))
	if err != nil {
		return apperr.NotFound()
	}
	if err := a.svc.DestroyRetiredKey(r.Context(), httpapi.Caller(r), id, keyID); err != nil {
		return err
	}
	out, err := a.svc.SettingsOf(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

type readBody struct {
	Volume    string    `json:"volume"`
	Protector string    `json:"protector"`
	Reason    string    `json:"reason"`
	Ticket    string    `json:"ticket"`
	RequestID uuid.UUID `json:"requestId"`
}

// read releases a key. The key is written by hand into a buffer that is
// zeroed afterward and never goes through a JSON encoder, a logger or an
// error; the answer is never cached.
func (a *API) read(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var b readBody
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	res, err := a.svc.Read(r.Context(), httpapi.Caller(r), id, keystore.ReadInput{
		Volume: b.Volume, Protector: b.Protector, Reason: b.Reason, Ticket: b.Ticket, RequestID: b.RequestID,
	})
	if err != nil {
		return err
	}
	defer res.Wipe()
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Pragma", "no-cache")
	if res.Pending != nil {
		httpapi.WriteJSON(w, http.StatusAccepted, map[string]any{"pending": res.Pending})
		return nil
	}
	for _, c := range res.Key {
		if (c < '0' || c > '9') && c != '-' && (c < 'a' || c > 'z') { // a BitLocker password, or a LUKS passphrase
			return errors.New("keystoreapi: the key is not in the form the console shows") // never says what it was
		}
	}
	out := make([]byte, 0, len(res.Key)+16)
	defer func() { clear(out[:cap(out)]) }()
	out = append(out, `{"key":"`...)
	out = append(out, res.Key...)
	out = append(out, `"}`...)
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(out) //nolint:gosec // digits and dashes only, checked above, in a JSON response
	return nil
}

func (a *API) requests(w http.ResponseWriter, r *http.Request) error {
	out, err := a.svc.Requests(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"requests": out})
	return nil
}

func (a *API) decide(approve bool) httpapi.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) error {
		id, err := httpapi.PathID(r)
		if err != nil {
			return err
		}
		out, err := a.svc.Decide(r.Context(), httpapi.Caller(r), id, approve)
		if err != nil {
			return err
		}
		w.Header().Set("Cache-Control", "no-store")
		httpapi.WriteJSON(w, http.StatusOK, out)
		return nil
	}
}

func (a *API) notices(w http.ResponseWriter, r *http.Request) error {
	out, err := a.svc.Notices(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"notices": out})
	return nil
}

func (a *API) alerts(w http.ResponseWriter, r *http.Request) error {
	out, err := a.svc.Alerts(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"alerts": out})
	return nil
}

func (a *API) resolveAlert(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	if err := a.svc.ResolveAlert(r.Context(), httpapi.Caller(r), id); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) settings(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.SettingsOf(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) setSettings(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var b struct {
		TwoPerson  *bool `json:"twoPerson"`
		LUKSEscrow *bool `json:"luksEscrow"`
	}
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	var out keystore.Settings
	if b.TwoPerson != nil {
		if out, err = a.svc.SetTwoPerson(r.Context(), httpapi.Caller(r), id, *b.TwoPerson); err != nil {
			return err
		}
	}
	if b.LUKSEscrow != nil {
		if out, err = a.svc.SetLUKSEscrow(r.Context(), httpapi.Caller(r), id, *b.LUKSEscrow); err != nil {
			return err
		}
	}
	if b.TwoPerson == nil && b.LUKSEscrow == nil {
		return apperr.Invalid("twoPerson", "Say which setting to change.")
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) device(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	out, err := a.svc.DeviceState(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) status(w http.ResponseWriter, r *http.Request) error {
	st, err := a.svc.Platform(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, st)
	return nil
}

// noStore keeps an answer out of every cache: these carry a recovery code, a
// bundle or the keystore's state.
func noStore(w http.ResponseWriter) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Pragma", "no-cache")
}

// setUp sets the keystore up. The answer carries the recovery code, shown
// once by the console and stored nowhere.
func (a *API) setUp(w http.ResponseWriter, r *http.Request) error {
	var b struct {
		Mode       string `json:"mode"`
		Passphrase string `json:"passphrase"`
	}
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	out, err := a.svc.SetUp(r.Context(), httpapi.Caller(r), b.Mode, []byte(b.Passphrase))
	if err != nil {
		return err
	}
	noStore(w)
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

// suggestPassphrase answers with a generated six-word passphrase, for the
// setup form's "Generate" button. The console shows it once; nothing keeps it.
func (a *API) suggestPassphrase(w http.ResponseWriter, r *http.Request) error {
	p, err := a.svc.SuggestPassphrase(httpapi.Caller(r))
	if err != nil {
		return err
	}
	noStore(w)
	httpapi.WriteJSON(w, http.StatusOK, map[string]string{"passphrase": p})
	return nil
}

func (a *API) unseal(w http.ResponseWriter, r *http.Request) error {
	var b struct {
		Passphrase string `json:"passphrase"`
	}
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	out, err := a.svc.Unseal(r.Context(), httpapi.Caller(r), []byte(b.Passphrase))
	if err != nil {
		return err
	}
	noStore(w)
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) verifyRecovery(w http.ResponseWriter, r *http.Request) error {
	var b struct {
		Version int    `json:"version"`
		Code    string `json:"code"`
	}
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	version, err := a.svc.VerifyRecovery(r.Context(), httpapi.Caller(r), b.Version, []byte(b.Code))
	if err != nil {
		return err
	}
	noStore(w)
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"version": version})
	return nil
}

// confirmRecovery finishes a version's setup with no recovery code typed back.
func (a *API) confirmRecovery(w http.ResponseWriter, r *http.Request) error {
	var b struct {
		Version int `json:"version"`
	}
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	version, err := a.svc.ConfirmRecovery(r.Context(), httpapi.Caller(r), b.Version)
	if err != nil {
		return err
	}
	noStore(w)
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"version": version})
	return nil
}

// bundle sends a KEK version's recovery bundle as a file to keep offline.
func (a *API) bundle(w http.ResponseWriter, r *http.Request) error {
	version, err := strconv.Atoi(r.PathValue("version"))
	if err != nil || version < 1 || version > 1_000_000 {
		return apperr.NotFound()
	}
	b, err := a.svc.RecoveryBundle(r.Context(), httpapi.Caller(r), version)
	if err != nil {
		return err
	}
	noStore(w)
	h := w.Header()
	h.Set("Content-Type", "application/octet-stream")
	h.Set("Content-Disposition", fmt.Sprintf(`attachment; filename="easyrmm-keystore-kek-v%d.bundle"`, version))
	h.Set("Content-Length", strconv.Itoa(len(b)))
	h.Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(b) //nolint:gosec // the keystore's own bundle file, sent as a download
	return nil
}

// recoveryFile sends everything a restore needs but the recovery code. The
// console adds the code in the browser and saves the one file.
func (a *API) recoveryFile(w http.ResponseWriter, r *http.Request) error {
	b, err := a.svc.RecoveryFile(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	noStore(w)
	h := w.Header()
	h.Set("Content-Type", "application/json; charset=utf-8")
	h.Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(b) //nolint:gosec // the keystore's own JSON document
	return nil
}

// restoreLost brings back the KEK versions a partial restore left out, into the
// open keystore, from a recovery file and the code.
func (a *API) restoreLost(w http.ResponseWriter, r *http.Request) error {
	var b struct {
		Code string          `json:"code"`
		File json.RawMessage `json:"file"`
	}
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	out, err := a.svc.RestoreLost(r.Context(), httpapi.Caller(r), []byte(b.Code), []byte(b.File))
	if err != nil {
		return err
	}
	noStore(w)
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

// restore gives the keystore its keys back from a recovery file and the code.
func (a *API) restore(w http.ResponseWriter, r *http.Request) error {
	var b struct {
		Mode       string          `json:"mode"`
		Passphrase string          `json:"passphrase"`
		Code       string          `json:"code"`
		File       json.RawMessage `json:"file"`
	}
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	out, err := a.svc.Restore(r.Context(), httpapi.Caller(r), b.Mode, []byte(b.Passphrase), []byte(b.Code), []byte(b.File))
	if err != nil {
		return err
	}
	noStore(w)
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) startOver(w http.ResponseWriter, r *http.Request) error {
	out, err := a.svc.StartOver(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	noStore(w)
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) newVersion(w http.ResponseWriter, r *http.Request) error {
	version, err := a.svc.NewKEKVersion(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	noStore(w)
	httpapi.WriteJSON(w, http.StatusCreated, map[string]any{"version": version})
	return nil
}

// destroyVersion destroys an old KEK version once nothing needs it. The
// recovery code is typed; the answer says which version went.
func (a *API) destroyVersion(w http.ResponseWriter, r *http.Request) error {
	version, err := strconv.Atoi(r.PathValue("version"))
	if err != nil || version < 1 {
		return apperr.NotFound()
	}
	var b struct {
		Code string `json:"code"`
	}
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	got, err := a.svc.DestroyKEKVersion(r.Context(), httpapi.Caller(r), version, []byte(b.Code))
	if err != nil {
		return err
	}
	noStore(w)
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"version": got})
	return nil
}

// changeProtection seals the keystore's keys again under another protection.
// The answer is the keystore's status: no key, no passphrase.
func (a *API) changeProtection(w http.ResponseWriter, r *http.Request) error {
	var b struct {
		Mode       string `json:"mode"`
		Passphrase string `json:"passphrase"`
		Current    string `json:"current"`
	}
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	out, err := a.svc.ChangeProtection(r.Context(), httpapi.Caller(r), b.Mode, []byte(b.Passphrase), []byte(b.Current))
	if err != nil {
		return err
	}
	noStore(w)
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

// escrowCheck reports where the re-check of every escrowed key stands.
func (a *API) escrowCheck(w http.ResponseWriter, r *http.Request) error {
	out, err := a.svc.RecheckResults(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	noStore(w)
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

// recheck starts the re-check of every escrowed key.
func (a *API) recheck(w http.ResponseWriter, r *http.Request) error {
	n, err := a.svc.RecheckEscrow(r.Context(), httpapi.Caller(r))
	if err != nil {
		return err
	}
	noStore(w)
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]any{"records": n})
	return nil
}

// escrowAgain asks the devices whose key did not open to escrow it again.
func (a *API) escrowAgain(w http.ResponseWriter, r *http.Request) error {
	var b struct {
		DeviceID *uuid.UUID `json:"deviceId"`
	}
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	n, err := a.svc.EscrowAgain(r.Context(), httpapi.Caller(r), b.DeviceID)
	if err != nil {
		return err
	}
	noStore(w)
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]any{"records": n})
	return nil
}

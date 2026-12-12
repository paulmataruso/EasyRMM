package keystoreapi

import (
	"net/http"
	"strconv"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// registerEncryption mounts the fleet encryption report, its history and the
// rotation a person asks for (ADR-0081, amended 2026-12-12). None returns a key.
func (a *API) registerEncryption(r func(string, httpapi.HandlerFunc)) {
	r("GET /api/v1/encryption/report", a.encryptionReport)
	r("GET /api/v1/encryption/history", a.encryptionHistory)
	r("POST /api/v1/devices/{id}/escrow/rotate", a.rotate)
}

// filterOf reads the organization, site and group of the query.
func filterOf(r *http.Request) (keystore.FleetFilter, error) {
	var f keystore.FleetFilter
	for name, dst := range map[string]*uuid.UUID{"organizationId": &f.Org, "siteId": &f.Site, "groupId": &f.Group} {
		v := r.URL.Query().Get(name)
		if v == "" {
			continue
		}
		id, err := uuid.Parse(v)
		if err != nil {
			return f, apperr.Invalid(name, "That is not a valid ID.")
		}
		*dst = id
	}
	return f, nil
}

func (a *API) encryptionReport(w http.ResponseWriter, r *http.Request) error {
	f, err := filterOf(r)
	if err != nil {
		return err
	}
	out, err := a.svc.EncryptionReport(r.Context(), httpapi.Caller(r), f)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) encryptionHistory(w http.ResponseWriter, r *http.Request) error {
	f, err := filterOf(r)
	if err != nil {
		return err
	}
	var device uuid.UUID
	if v := r.URL.Query().Get("deviceId"); v != "" {
		if device, err = uuid.Parse(v); err != nil {
			return apperr.Invalid("deviceId", "That is not a valid ID.")
		}
	}
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	out, err := a.svc.EncryptionHistory(r.Context(), httpapi.Caller(r), device, f, limit)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"events": out})
	return nil
}

type rotateBody struct {
	Volume string `json:"volume"`
}

// rotate asks for a volume's recovery key to be rotated: BitLocker or LUKS.
func (a *API) rotate(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var b rotateBody
	if err := httpapi.DecodeJSON(w, r, &b); err != nil {
		return err
	}
	if b.Volume == "" || len(b.Volume) > 128 {
		return apperr.Invalid("volume", "Name the volume.")
	}
	if err := a.svc.RequestRotation(r.Context(), httpapi.Caller(r), id, b.Volume); err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]any{"requested": true})
	return nil
}

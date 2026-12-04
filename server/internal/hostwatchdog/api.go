package hostwatchdog

import (
	"encoding/json"
	"net/http"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// StepUp is the session's step-up check (ADR-0055); Sessions implements it.
type StepUp interface{ StepUp(*http.Request) error }

// Register mounts the routes, for super administrators.
func (s *Service) Register(mux *http.ServeMux, su StepUp) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(func(w http.ResponseWriter, r *http.Request) error {
			id := httpapi.IdentityFrom(r.Context())
			if id == nil || !id.Principal.IsSuperAdmin() {
				return apperr.ErrForbidden
			}
			return h(w, r)
		})))
	}
	r("GET /api/v1/updater/watchdog", func(w http.ResponseWriter, r *http.Request) error {
		v, err := s.Get(r.Context())
		if err != nil {
			return err
		}
		httpapi.WriteJSON(w, http.StatusOK, v)
		return nil
	})
	r("PUT /api/v1/updater/watchdog", func(w http.ResponseWriter, r *http.Request) error {
		var in UpdateInput
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8192)).Decode(&in); err != nil {
			return &httpapi.Error{Status: http.StatusBadRequest, Code: "invalid_request", Message: "The request is not valid JSON."}
		}
		v, err := s.Update(r.Context(), httpapi.Actor(r), in, func() error { return su.StepUp(r) })
		if err != nil {
			return err
		}
		httpapi.WriteJSON(w, http.StatusOK, v)
		return nil
	})
	r("POST /api/v1/updater/watchdog/acknowledge", func(w http.ResponseWriter, r *http.Request) error {
		if err := s.Acknowledge(r.Context(), httpapi.Actor(r)); err != nil {
			return err
		}
		v, err := s.Get(r.Context())
		if err != nil {
			return err
		}
		httpapi.WriteJSON(w, http.StatusOK, v)
		return nil
	})
	r("POST /api/v1/updater/watchdog/heartbeat-test", func(w http.ResponseWriter, r *http.Request) error {
		hb, err := s.TestHeartbeat(r.Context())
		if err != nil {
			return err
		}
		httpapi.WriteJSON(w, http.StatusOK, hb)
		return nil
	})
}

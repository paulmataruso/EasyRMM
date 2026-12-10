package agentapi

import (
	"context"
	"net/http"
	"strconv"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// Captures is the capture store the agent's packet-capture calls reach
// (package capture, ADR-0107).
type Captures interface {
	AgentStatus(ctx context.Context, device, id uuid.UUID) (agentproto.CaptureStatus, error)
	AgentChunk(ctx context.Context, device, id uuid.UUID, offset int64, gz []byte) error
	AgentDone(ctx context.Context, device, id uuid.UUID, d agentproto.CaptureDone) error
}

// WithCaptures enables the packet-capture routes.
func (a *API) WithCaptures(c Captures) *API {
	a.captures = c
	return a
}

func (a *API) registerCaptures(mux *http.ServeMux) {
	if a.captures == nil {
		return
	}
	mux.Handle("GET /api/agent/v1/captures/{id}", httpapi.Handle(a.signed(a.captureStatus)))
	mux.Handle("POST /api/agent/v1/captures/{id}/data", httpapi.Handle(a.signedLimit(agentproto.MaxCaptureChunkBody, a.captureData)))
	mux.Handle("POST /api/agent/v1/captures/{id}/done", httpapi.Handle(a.signed(a.captureDone)))
}

func captureID(r *http.Request) (uuid.UUID, error) {
	id, err := uuid.Parse(r.PathValue("id"))
	if err != nil {
		return uuid.Nil, httpapi.ErrNotFound
	}
	return id, nil
}

func (a *API) captureStatus(w http.ResponseWriter, r *http.Request, d *agents.Device, _ []byte) error {
	id, err := captureID(r)
	if err != nil {
		return err
	}
	st, err := a.captures.AgentStatus(r.Context(), d.ID, id)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, st)
	return nil
}

func (a *API) captureData(w http.ResponseWriter, r *http.Request, d *agents.Device, body []byte) error {
	id, err := captureID(r)
	if err != nil {
		return err
	}
	offset, err := strconv.ParseInt(r.URL.Query().Get("offset"), 10, 64)
	if err != nil || offset < 0 {
		return httpapi.BadRequest("The chunk's offset is not a number.")
	}
	if err := a.captures.AgentChunk(r.Context(), d.ID, id, offset, body); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) captureDone(w http.ResponseWriter, r *http.Request, d *agents.Device, body []byte) error {
	id, err := captureID(r)
	if err != nil {
		return err
	}
	var in agentproto.CaptureDone
	if err := decode(r, body, &in); err != nil {
		return err
	}
	if err := a.captures.AgentDone(r.Context(), d.ID, id, in); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

package agentapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// HypervRelay is the host agent's end of a Hyper-V console or guest RDP session (ADR-0104): the outbound stream the
// agent dials, which carries the target's bytes.
type HypervRelay interface {
	Agent(w http.ResponseWriter, r *http.Request, device, session uuid.UUID, token string) error
}

// WithHypervRelay serves the agent's relay stream from h.
func (a *API) WithHypervRelay(h HypervRelay) *API {
	a.hvrelay = h
	return a
}

func (a *API) registerHypervRelay(mux *http.ServeMux) {
	if a.hvrelay == nil {
		return
	}
	// The request is signed like every agent request; the one-time token is in a header, never in the URL.
	mux.Handle("GET /api/agent/v1/hyperv/relay/{sessionId}", httpapi.Handle(a.signedWith(1024, nil, a.hypervRelay)))
}

func (a *API) hypervRelay(w http.ResponseWriter, r *http.Request, d *agents.Device, _ []byte) error {
	sid, err := httpapi.PathUUID(r, "sessionId")
	if err != nil {
		return err
	}
	return a.hvrelay.Agent(w, r, d.ID, sid, r.Header.Get(hvaccess.AgentTokenHeader))
}

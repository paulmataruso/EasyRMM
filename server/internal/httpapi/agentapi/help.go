package agentapi

import (
	"context"
	"net/http"
	"net/netip"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// Help is Get help as a computer's agent reaches it (package helpdesk,
// ADR-0121).
type Help interface {
	State(ctx context.Context, device uuid.UUID) (*agentproto.HelpState, error)
	Submit(ctx context.Context, device uuid.UUID, ip netip.Addr, in agentproto.HelpSubmit) (*agentproto.HelpSubmitAnswer, error)
	Answer(ctx context.Context, device uuid.UUID, ip netip.Addr, in agentproto.HelpConnectAnswer) error
}

// WithHelp enables the Get help routes.
func (a *API) WithHelp(h Help) *API {
	a.help = h
	return a
}

func (a *API) registerHelp(mux *http.ServeMux) {
	if a.help == nil {
		return
	}
	mux.Handle("GET "+agentproto.PathHelpState, httpapi.Handle(a.signed(a.helpState)))
	mux.Handle("POST "+agentproto.PathHelpRequests, httpapi.Handle(a.signedLimit(agentproto.MaxHelpSubmitBody, a.helpSubmit)))
	mux.Handle("POST "+agentproto.PathHelpConnect, httpapi.Handle(a.signed(a.helpConnect)))
}

func (a *API) helpState(w http.ResponseWriter, r *http.Request, d *agents.Device, _ []byte) error {
	st, err := a.help.State(r.Context(), d.ID)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, st)
	return nil
}

func (a *API) helpSubmit(w http.ResponseWriter, r *http.Request, d *agents.Device, body []byte) error {
	var in agentproto.HelpSubmit
	if err := decode(r, body, &in); err != nil {
		return err
	}
	out, err := a.help.Submit(r.Context(), d.ID, httpapi.ClientIP(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) helpConnect(w http.ResponseWriter, r *http.Request, d *agents.Device, body []byte) error {
	var in agentproto.HelpConnectAnswer
	if err := decode(r, body, &in); err != nil {
		return err
	}
	if err := a.help.Answer(r.Context(), d.ID, httpapi.ClientIP(r), in); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

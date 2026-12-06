package hypervapi

import (
	"context"
	"net/http"
	"strconv"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/relay"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// RelayAPI serves the routes of the VM console and of RDP through the host (ADR-0104). The host agent's own stream is
// served by the agent API (agentapi), which owns the signed-request check.
type RelayAPI struct {
	svc    *relay.Service
	stepUp StepUp
	creds  ConsoleFlag
}

// ConsoleFlag marks a saved credential as allowed for VM consoles (rdpcreds.Service).
type ConsoleFlag interface {
	SetAllowedForVMConsole(ctx context.Context, c access.Caller, deviceID, id uuid.UUID, allowed bool) error
}

// NewRelay builds the API.
func NewRelay(svc *relay.Service, stepUp StepUp, creds ConsoleFlag) *RelayAPI {
	return &RelayAPI{svc: svc, stepUp: stepUp, creds: creds}
}

// Register mounts the routes. Every route requires a fully signed-in session; the service checks the rights.
func (a *RelayAPI) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("POST /api/v1/hyperv/hosts/{deviceId}/vms/{vmId}/sessions", a.open)
	r("GET /api/v1/hyperv/hosts/{deviceId}/sessions", a.list)
	r("DELETE /api/v1/hyperv/hosts/{deviceId}/sessions/{sessionId}", a.end)
	r("GET /api/v1/hyperv/relay/{sessionId}/stream", a.stream)
	r("GET /api/v1/hyperv/hosts/{deviceId}/vms/{vmId}/console.rdp", a.rdpFile)
	r("PUT /api/v1/devices/{deviceId}/rdp-credentials/{credentialId}/vm-console", a.consoleFlag)
	r("GET /api/v1/hyperv/relay-settings", a.getSettings)
	r("PUT /api/v1/hyperv/relay-settings", a.putSettings)
	r("GET /api/v1/organizations/{orgId}/hyperv/access-settings", a.getOrgSettings)
	r("PUT /api/v1/organizations/{orgId}/hyperv/access-settings", a.putOrgSettings)
}

func (a *RelayAPI) open(w http.ResponseWriter, r *http.Request) error {
	host, err := httpapi.PathUUID(r, "deviceId")
	if err != nil {
		return err
	}
	id := httpapi.IdentityFrom(r.Context())
	if id == nil || id.Session == nil {
		return apperr.Forbidden() // a session, not an API key: the ticket is bound to it
	}
	var in relay.OpenInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		in.Credential.Password.Zero()
		return err
	}
	// Every open needs a step-up, the first check after the body is read so a typed password is zeroed on a refusal.
	if err := a.stepUp.StepUp(r); err != nil {
		in.Credential.Password.Zero()
		return err
	}
	in.Host, in.VMID, in.WebSession = host, r.PathValue("vmId"), id.Session.ID
	res, err := a.svc.Open(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, res)
	return nil
}

func (a *RelayAPI) list(w http.ResponseWriter, r *http.Request) error {
	host, err := httpapi.PathUUID(r, "deviceId")
	if err != nil {
		return err
	}
	items, err := a.svc.List(r.Context(), httpapi.Caller(r), host, 50)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"items": items})
	return nil
}

func (a *RelayAPI) end(w http.ResponseWriter, r *http.Request) error {
	host, err := httpapi.PathUUID(r, "deviceId")
	if err != nil {
		return err
	}
	sid, err := httpapi.PathUUID(r, "sessionId")
	if err != nil {
		return err
	}
	if err := a.svc.End(r.Context(), httpapi.Caller(r), host, sid); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

// stream is the viewer's WebSocket. The ticket is in the query (a browser cannot send a header on a WebSocket); it is
// single use, 30 seconds, and the access log drops the query string.
func (a *RelayAPI) stream(w http.ResponseWriter, r *http.Request) error {
	sid, err := httpapi.PathUUID(r, "sessionId")
	if err != nil {
		return err
	}
	id := httpapi.IdentityFrom(r.Context())
	if id == nil || id.Session == nil {
		return apperr.NotFound()
	}
	w.Header().Set("Referrer-Policy", "no-referrer")
	return a.svc.Browser(w, r, httpapi.Caller(r), id.Session.ID, sid, r.URL.Query().Get("ticket"))
}

func (a *RelayAPI) rdpFile(w http.ResponseWriter, r *http.Request) error {
	host, err := httpapi.PathUUID(r, "deviceId")
	if err != nil {
		return err
	}
	if err := a.stepUp.StepUp(r); err != nil {
		return err
	}
	q := r.URL.Query()
	body, name, err := a.svc.ConsoleRDPFile(r.Context(), httpapi.Caller(r), host, r.PathValue("vmId"), q.Get("address"), q.Get("username"))
	if err != nil {
		return err
	}
	h := w.Header()
	h.Set("Content-Type", "application/x-rdp")
	h.Set("Content-Disposition", `attachment; filename="`+name+`"`)
	h.Set("Content-Length", strconv.Itoa(len(body)))
	h.Set("Cache-Control", "no-store")
	_, _ = w.Write(body) //nolint:gosec // G705: a download of type application/x-rdp with Content-Disposition attachment, never rendered as HTML
	return nil
}

func (a *RelayAPI) consoleFlag(w http.ResponseWriter, r *http.Request) error {
	dev, err := httpapi.PathUUID(r, "deviceId")
	if err != nil {
		return err
	}
	cred, err := httpapi.PathUUID(r, "credentialId")
	if err != nil {
		return err
	}
	var in struct {
		Allowed bool `json:"allowed"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.stepUp.StepUp(r); err != nil {
		return err
	}
	if err := a.creds.SetAllowedForVMConsole(r.Context(), httpapi.Caller(r), dev, cred, in.Allowed); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *RelayAPI) getSettings(w http.ResponseWriter, r *http.Request) error {
	if err := httpapi.Caller(r).RequireGlobal(rbac.PermSettingsManage); err != nil {
		return err
	}
	st, err := a.svc.Settings(r.Context())
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, st)
	return nil
}

func (a *RelayAPI) putSettings(w http.ResponseWriter, r *http.Request) error {
	var in relay.Settings
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.stepUp.StepUp(r); err != nil {
		return err
	}
	st, err := a.svc.SetSettings(r.Context(), httpapi.Caller(r), in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, st)
	return nil
}

func (a *RelayAPI) getOrgSettings(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathUUID(r, "orgId")
	if err != nil {
		return err
	}
	on, err := a.svc.GuestClipboardFor(r.Context(), httpapi.Caller(r), org)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"guestRdpClipboard": on})
	return nil
}

func (a *RelayAPI) putOrgSettings(w http.ResponseWriter, r *http.Request) error {
	org, err := httpapi.PathUUID(r, "orgId")
	if err != nil {
		return err
	}
	var in struct {
		GuestRDPClipboard bool `json:"guestRdpClipboard"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.stepUp.StepUp(r); err != nil {
		return err
	}
	if err := a.svc.SetGuestClipboard(r.Context(), httpapi.Caller(r), org, in.GuestRDPClipboard); err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusOK, map[string]any{"guestRdpClipboard": in.GuestRDPClipboard})
	return nil
}

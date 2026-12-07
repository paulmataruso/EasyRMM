package hypervapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/agentinstall"
)

// InstallAPI serves the one-click agent install of a Hyper-V virtual machine (ADR-0104, plan section 7). It has its own routes file, and
// its own Register, so that no shared hunk of the API's wiring carries it.
//
// Every answer is marked no-store. No request body is ever logged, and a password is decoded straight into bytes that the service zeroes.
type InstallAPI struct {
	svc    *agentinstall.Service
	stepUp StepUp
}

// NewInstall builds the API.
func NewInstall(svc *agentinstall.Service, stepUp StepUp) *InstallAPI {
	return &InstallAPI{svc: svc, stepUp: stepUp}
}

// Register mounts the routes. Every route requires a fully signed-in session; the service checks the rights.
func (a *InstallAPI) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/hyperv/hosts/{deviceId}/vms/{vmId}/agent-install", a.options)
	r("POST /api/v1/hyperv/hosts/{deviceId}/vms/{vmId}/agent-install/probe", a.probe)
	r("POST /api/v1/hyperv/hosts/{deviceId}/vms/{vmId}/agent-install/check", a.check)
	r("POST /api/v1/hyperv/hosts/{deviceId}/vms/{vmId}/agent-install", a.install)
	r("GET /api/v1/hyperv/agent-installs/{installId}", a.get)
	r("POST /api/v1/hyperv/agent-installs/{installId}/cancel", a.cancel)
	r("POST /api/v1/hyperv/agent-installs/{installId}/cleanup", a.cleanup)
}

type accountBody struct {
	GuestUser     string          `json:"guestUser"`
	GuestPassword hvaccess.Secret `json:"guestPassword"`
}

func (b accountBody) account() agentinstall.Account {
	return agentinstall.Account{User: b.GuestUser, Password: b.GuestPassword}
}

func (a *InstallAPI) path(r *http.Request) (host uuid.UUID, vm string, err error) {
	host, err = httpapi.PathUUID(r, "deviceId")
	return host, r.PathValue("vmId"), err
}

func (a *InstallAPI) options(w http.ResponseWriter, r *http.Request) error {
	host, vm, err := a.path(r)
	if err != nil {
		return err
	}
	o, err := a.svc.Options(r.Context(), httpapi.Caller(r), host, vm)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, o)
	return nil
}

func (a *InstallAPI) probe(w http.ResponseWriter, r *http.Request) error {
	host, vm, err := a.path(r)
	if err != nil {
		return err
	}
	run, err := a.svc.Probe(r.Context(), httpapi.Caller(r), host, vm)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]any{"runId": run})
	return nil
}

func (a *InstallAPI) check(w http.ResponseWriter, r *http.Request) error {
	host, vm, err := a.path(r)
	if err != nil {
		return err
	}
	var in struct {
		accountBody
		ServerURL string `json:"serverUrl"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		in.GuestPassword.Zero()
		return err
	}
	run, err := a.svc.Check(r.Context(), httpapi.Caller(r), agentinstall.CheckInput{Host: host, VMID: vm, ServerURL: in.ServerURL, Account: in.account()})
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]any{"runId": run})
	return nil
}

func (a *InstallAPI) install(w http.ResponseWriter, r *http.Request) error {
	host, vm, err := a.path(r)
	if err != nil {
		return err
	}
	var in struct {
		accountBody
		CheckRunID uuid.UUID `json:"checkRunId"`
		SiteID     uuid.UUID `json:"siteId"`
		ServerURL  string    `json:"serverUrl"`
		Confirm    string    `json:"confirm"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		in.GuestPassword.Zero()
		return err
	}
	// The first check after the body is read, so a typed password is zeroed on a refusal.
	if err := a.stepUp.StepUp(r); err != nil {
		in.GuestPassword.Zero()
		return err
	}
	x, err := a.svc.Install(r.Context(), httpapi.Caller(r), agentinstall.InstallInput{Host: host, VMID: vm, CheckRun: in.CheckRunID, SiteID: in.SiteID,
		ServerURL: in.ServerURL, Account: in.account(), Confirm: in.Confirm})
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusCreated, x)
	return nil
}

func (a *InstallAPI) get(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathUUID(r, "installId")
	if err != nil {
		return err
	}
	x, err := a.svc.Get(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *InstallAPI) cancel(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathUUID(r, "installId")
	if err != nil {
		return err
	}
	x, err := a.svc.Cancel(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusOK, x)
	return nil
}

func (a *InstallAPI) cleanup(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathUUID(r, "installId")
	if err != nil {
		return err
	}
	var in struct {
		accountBody
		Confirm string `json:"confirm"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		in.GuestPassword.Zero()
		return err
	}
	if err := a.stepUp.StepUp(r); err != nil {
		in.GuestPassword.Zero()
		return err
	}
	run, err := a.svc.Cleanup(r.Context(), httpapi.Caller(r), agentinstall.CleanupInput{ID: id, Account: in.account(), Confirm: in.Confirm})
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]any{"runId": run})
	return nil
}

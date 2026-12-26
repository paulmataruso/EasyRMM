package hypervapi

import (
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/agentinstall"
)

// InstallAPI serves the one-click agent install of a Hyper-V virtual machine (ADR-0104, plan section 7). It has its own routes file, and
// its own Register, so that no shared hunk of the API's wiring carries it.
//
// An install and a check take no account when a saved one applies: the service resolves it, and answers account_needed when none does.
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
	r("POST /api/v1/hyperv/hosts/{deviceId}/vms/{vmId}/agent-install/ssh-probe", a.sshProbe)
	r("POST /api/v1/hyperv/hosts/{deviceId}/vms/{vmId}/agent-install/check", a.check)
	r("POST /api/v1/hyperv/hosts/{deviceId}/vms/{vmId}/agent-install", a.install)
	r("GET /api/v1/hyperv/agent-installs/{installId}", a.get)
	r("POST /api/v1/hyperv/agent-installs/{installId}/cancel", a.cancel)
	r("POST /api/v1/hyperv/agent-installs/{installId}/cleanup", a.cleanup)
}

type accountBody struct {
	GuestUser     string          `json:"guestUser"`
	GuestPassword hvaccess.Secret `json:"guestPassword"`
	// UseADAccount asks for the Active Directory account in place of a typed one (ADR-0125).
	UseADAccount bool `json:"useAdAccount"`
}

func (b accountBody) account() agentinstall.Account {
	return agentinstall.Account{User: b.GuestUser, Password: b.GuestPassword, UseAD: b.UseADAccount}
}

// sshBody is what a Linux guest adds: where to go, the host key the operator confirmed, a key (base64 of its PEM) and the sudo password. Every
// secret decodes straight into bytes that the service zeroes.
type sshBody struct {
	OS            string          `json:"os"`
	SSHAddress    string          `json:"sshAddress"`
	SSHPort       int             `json:"sshPort"`
	SSHHostKey    string          `json:"sshHostKey"`
	SSHPrivateKey hvaccess.Secret `json:"sshPrivateKey"`
	SSHPassphrase hvaccess.Secret `json:"sshKeyPassphrase"`
	SudoPassword  hvaccess.Secret `json:"sudoPassword"`
}

func (b *sshBody) ssh() *agentinstall.SSH {
	if b.OS != "linux" {
		return nil
	}
	return &agentinstall.SSH{Address: b.SSHAddress, Port: b.SSHPort, HostKey: b.SSHHostKey, PrivateKey: b.SSHPrivateKey, KeyPassphrase: b.SSHPassphrase, SudoPassword: b.SudoPassword}
}

// zero wipes every secret a body holds, for a request refused before the service took them.
func (b *sshBody) zero() {
	b.SSHPrivateKey.Zero()
	b.SSHPassphrase.Zero()
	b.SudoPassword.Zero()
}

// webSession is the signed-in session of the request: a saved account is used for a session, not for an API key.
func webSession(r *http.Request) (uuid.UUID, error) {
	id := httpapi.IdentityFrom(r.Context())
	if id == nil || id.Session == nil {
		return uuid.Nil, apperr.Forbidden()
	}
	return id.Session.ID, nil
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

// sshProbe has the host's agent read a Linux guest's SSH host key and banner. It takes no credential.
func (a *InstallAPI) sshProbe(w http.ResponseWriter, r *http.Request) error {
	host, vm, err := a.path(r)
	if err != nil {
		return err
	}
	var in struct {
		Address string `json:"sshAddress"`
		Port    int    `json:"sshPort"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	run, err := a.svc.ProbeSSH(r.Context(), httpapi.Caller(r), host, vm, in.Address, in.Port)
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
	web, err := webSession(r)
	if err != nil {
		return err
	}
	var in struct {
		accountBody
		sshBody
		ServerURL string `json:"serverUrl"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		in.GuestPassword.Zero()
		in.zero()
		return err
	}
	// A saved account is opened for the check, so the check asks for the second factor as the install does.
	if err := a.stepUp.StepUp(r); err != nil {
		in.GuestPassword.Zero()
		in.zero()
		return err
	}
	run, err := a.svc.Check(r.Context(), httpapi.Caller(r), agentinstall.CheckInput{WebSession: web, Host: host, VMID: vm, ServerURL: in.ServerURL, OS: in.OS, Account: in.account(), SSH: in.ssh()})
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
	web, err := webSession(r)
	if err != nil {
		return err
	}
	var in struct {
		accountBody
		sshBody
		CheckRunID uuid.UUID `json:"checkRunId"`
		ServerURL  string    `json:"serverUrl"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		in.GuestPassword.Zero()
		in.zero()
		return err
	}
	// The first check after the body is read, so a typed password is zeroed on a refusal.
	if err := a.stepUp.StepUp(r); err != nil {
		in.GuestPassword.Zero()
		in.zero()
		return err
	}
	x, err := a.svc.Install(r.Context(), httpapi.Caller(r), agentinstall.InstallInput{WebSession: web, Host: host, VMID: vm, CheckRun: in.CheckRunID,
		ServerURL: in.ServerURL, OS: in.OS, Account: in.account(), SSH: in.ssh()})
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
		sshBody
		Confirm string `json:"confirm"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		in.GuestPassword.Zero()
		in.zero()
		return err
	}
	if err := a.stepUp.StepUp(r); err != nil {
		in.GuestPassword.Zero()
		in.zero()
		return err
	}
	// The install's own kind says whether the SSH secrets are used, not the request; where the install went is the install's own record.
	secrets := &agentinstall.SSH{PrivateKey: in.SSHPrivateKey, KeyPassphrase: in.SSHPassphrase, SudoPassword: in.SudoPassword}
	run, err := a.svc.Cleanup(r.Context(), httpapi.Caller(r), agentinstall.CleanupInput{ID: id, Account: in.account(), SSH: secrets, Confirm: in.Confirm})
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]any{"runId": run})
	return nil
}

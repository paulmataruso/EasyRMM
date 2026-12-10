// Package cabackupsapi serves the routes of the certificate authority's backups and restores (ADR-0103). The services check
// every permission, step-up and confirmation; the handlers only read the request and answer. Nothing here answers a
// password except the one route that shows it, once, with no-store.
package cabackupsapi

import (
	"context"
	"net/http"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/cabackups"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// Service is what the routes use of cabackups.Service.
type Service interface {
	GetPolicy(ctx context.Context, c access.Caller, deviceID uuid.UUID) (*cabackups.PolicyView, error)
	SetPolicy(ctx context.Context, c access.Caller, deviceID uuid.UUID, in cabackups.PolicyInput) (*cabackups.Policy, error)
	ListBackups(ctx context.Context, c access.Caller, device, org *uuid.UUID, limit int) ([]*cabackups.Backup, error)
	StartBackup(ctx context.Context, c access.Caller, deviceID uuid.UUID, trigger string) (*cabackups.Backup, error)
	ListRestores(ctx context.Context, c access.Caller, deviceID uuid.UUID) ([]*cabackups.Restore, error)
	GetBackup(ctx context.Context, c access.Caller, id uuid.UUID) (*cabackups.Backup, error)
	StartVerify(ctx context.Context, c access.Caller, id uuid.UUID, kind cabackups.VerifyKind) error
	CreateDownloadLink(ctx context.Context, c access.Caller, id uuid.UUID, in cabackups.DownloadRequest) (*cabackups.Link, error)
	OpenDownload(ctx context.Context, token string, user, session uuid.UUID, actor audit.Actor) (*cabackups.Download, error)
	ShowPassword(ctx context.Context, c access.Caller, id uuid.UUID, in cabackups.PasswordRequest) (*keystore.RevealResult, error)
	DeleteBackup(ctx context.Context, c access.Caller, id uuid.UUID, reason string) error
	ListApprovals(ctx context.Context, c access.Caller, backupID uuid.UUID) ([]cabackups.Approval, error)
	RequestApproval(ctx context.Context, c access.Caller, backupID uuid.UUID, purpose, reason string) (*cabackups.Approval, error)
	DecideApproval(ctx context.Context, c access.Caller, id uuid.UUID, approve bool) (*cabackups.Approval, error)
	PreviewRestore(ctx context.Context, c access.Caller, backupID uuid.UUID) (*cabackups.RestorePreview, error)
	StartRestore(ctx context.Context, c access.Caller, backupID uuid.UUID, in cabackups.RestoreInput) (*cabackups.Restore, error)
	GetRestore(ctx context.Context, c access.Caller, id uuid.UUID) (*cabackups.Restore, error)
}

// API serves the routes.
type API struct {
	svc Service
}

// New builds the API.
func New(svc Service) *API { return &API{svc: svc} }

// Register mounts the routes. Every route requires a fully signed-in session.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(h)))
	}
	r("GET /api/v1/devices/{id}/ca-backups/policy", a.getPolicy)
	r("PUT /api/v1/devices/{id}/ca-backups/policy", a.setPolicy)
	r("GET /api/v1/devices/{id}/ca-backups", a.listForDevice)
	r("POST /api/v1/devices/{id}/ca-backups", a.backUp)
	r("GET /api/v1/devices/{id}/ca-restores", a.listRestores)
	r("GET /api/v1/organizations/{id}/ca-backups", a.listForOrg)
	r("GET /api/v1/ca-backups/{id}", a.get)
	r("POST /api/v1/ca-backups/{id}/verify", a.verify)
	r("POST /api/v1/ca-backups/{id}/download-link", a.downloadLink)
	r("GET /api/v1/ca-backup-downloads/{token}", a.download)
	r("POST /api/v1/ca-backups/{id}/password", a.password)
	r("POST /api/v1/ca-backups/{id}/delete", a.remove)
	r("GET /api/v1/ca-backups/{id}/approvals", a.listApprovals)
	r("POST /api/v1/ca-backups/{id}/approvals", a.askApproval)
	r("POST /api/v1/ca-backup-approvals/{id}/decision", a.decide)
	r("GET /api/v1/ca-backups/{id}/restore-preview", a.previewRestore)
	r("POST /api/v1/ca-backups/{id}/restore", a.restore)
	r("GET /api/v1/ca-restores/{id}", a.getRestore)
}

func reply(w http.ResponseWriter, v any) error {
	httpapi.WriteJSON(w, http.StatusOK, v)
	return nil
}

func (a *API) getPolicy(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	v, err := a.svc.GetPolicy(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	return reply(w, v)
}

func (a *API) setPolicy(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in cabackups.PolicyInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	p, err := a.svc.SetPolicy(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	return reply(w, p)
}

func (a *API) listForDevice(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.ListBackups(r.Context(), httpapi.Caller(r), &id, nil, 200)
	if err != nil {
		return err
	}
	return reply(w, map[string]any{"items": items})
}

func (a *API) listForOrg(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.ListBackups(r.Context(), httpapi.Caller(r), nil, &id, 500)
	if err != nil {
		return err
	}
	return reply(w, map[string]any{"items": items})
}

func (a *API) backUp(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	b, err := a.svc.StartBackup(r.Context(), httpapi.Caller(r), id, cabackups.TriggerManual)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, b)
	return nil
}

func (a *API) listRestores(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.ListRestores(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	return reply(w, map[string]any{"items": items})
}

func (a *API) get(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	b, err := a.svc.GetBackup(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	return reply(w, b)
}

func (a *API) verify(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Kind cabackups.VerifyKind `json:"kind"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.svc.StartVerify(r.Context(), httpapi.Caller(r), id, in.Kind); err != nil {
		return err
	}
	w.WriteHeader(http.StatusAccepted)
	return nil
}

// session returns the signed-in session a link is bound to. An API key has none, so it gets no link.
func session(r *http.Request) (user, session uuid.UUID, err error) {
	id := httpapi.IdentityFrom(r.Context())
	if id == nil || id.APIKey || id.Session == nil || id.User == nil {
		return uuid.Nil, uuid.Nil, apperr.Forbidden()
	}
	return id.User.ID, id.Session.ID, nil
}

func (a *API) downloadLink(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Reason   string     `json:"reason"`
		Approval *uuid.UUID `json:"approval"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	_, sess, err := session(r)
	if err != nil {
		return err
	}
	l, err := a.svc.CreateDownloadLink(r.Context(), httpapi.Caller(r), id, cabackups.DownloadRequest{Reason: in.Reason, Approval: in.Approval, Session: sess})
	if err != nil {
		return err
	}
	w.Header().Set("Cache-Control", "no-store")
	return reply(w, l)
}

// download serves the zip for a link. The link names no backup: it is looked up by its token, and it works once, for the
// session that asked.
func (a *API) download(w http.ResponseWriter, r *http.Request) error {
	user, sess, err := session(r)
	if err != nil {
		return err
	}
	d, err := a.svc.OpenDownload(r.Context(), r.PathValue("token"), user, sess, httpapi.Actor(r))
	if err != nil {
		return err
	}
	h := w.Header()
	h.Set("Content-Type", "application/zip")
	h.Set("Content-Disposition", `attachment; filename="`+d.Filename+`"`)
	h.Set("Cache-Control", "no-store")
	// The status is sent with the first byte; a failure after that ends the connection, which the browser shows as a failed
	// download, never as a short good file.
	return d.Stream(w)
}

func (a *API) password(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in cabackups.PasswordRequest
	var body struct {
		Reason   string     `json:"reason"`
		Approval *uuid.UUID `json:"approval"`
	}
	if err := httpapi.DecodeJSON(w, r, &body); err != nil {
		return err
	}
	in.Reason, in.Approval = body.Reason, body.Approval
	res, err := a.svc.ShowPassword(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	defer res.Wipe()
	w.Header().Set("Cache-Control", "no-store")
	return reply(w, map[string]string{"password": string(res.Secret)})
}

func (a *API) remove(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Reason string `json:"reason"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	if err := a.svc.DeleteBackup(r.Context(), httpapi.Caller(r), id, in.Reason); err != nil {
		return err
	}
	w.WriteHeader(http.StatusNoContent)
	return nil
}

func (a *API) listApprovals(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	items, err := a.svc.ListApprovals(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	return reply(w, map[string]any{"items": items})
}

func (a *API) askApproval(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Purpose string `json:"purpose"`
		Reason  string `json:"reason"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	ap, err := a.svc.RequestApproval(r.Context(), httpapi.Caller(r), id, in.Purpose, in.Reason)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusCreated, ap)
	return nil
}

func (a *API) decide(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in struct {
		Approve bool `json:"approve"`
	}
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	ap, err := a.svc.DecideApproval(r.Context(), httpapi.Caller(r), id, in.Approve)
	if err != nil {
		return err
	}
	return reply(w, ap)
}

func (a *API) previewRestore(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	p, err := a.svc.PreviewRestore(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	return reply(w, p)
}

func (a *API) restore(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	var in cabackups.RestoreInput
	if err := httpapi.DecodeJSON(w, r, &in); err != nil {
		return err
	}
	rs, err := a.svc.StartRestore(r.Context(), httpapi.Caller(r), id, in)
	if err != nil {
		return err
	}
	httpapi.WriteJSON(w, http.StatusAccepted, rs)
	return nil
}

func (a *API) getRestore(w http.ResponseWriter, r *http.Request) error {
	id, err := httpapi.PathID(r)
	if err != nil {
		return err
	}
	rs, err := a.svc.GetRestore(r.Context(), httpapi.Caller(r), id)
	if err != nil {
		return err
	}
	return reply(w, rs)
}

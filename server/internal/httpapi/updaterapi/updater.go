// Package updaterapi exposes the deployment page (ADR-0052): what the host's
// updater reports through its status directory, and asking it for an upgrade
// or a rollback through its requests directory. The server does not import
// the updater: the response structs below mirror its status.json. Every
// route is for super administrators.
package updaterapi

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

const (
	statusFile = "status.json"
	holdFile   = "hold"
	// maxStatusSize bounds what the server reads of status.json.
	maxStatusSize = 1 << 20
)

// Auditor records audit events.
type Auditor interface {
	Record(ctx context.Context, e audit.Event) error
}

// API serves the deployment routes.
type API struct {
	statusDir   string
	requestsDir string
	version     string
	audit       Auditor
}

// New builds the API. requestsDir is empty when requests are not configured.
func New(statusDir, requestsDir, version string, a Auditor) *API {
	return &API{statusDir: statusDir, requestsDir: requestsDir, version: version, audit: a}
}

// Register mounts the routes.
func (a *API) Register(mux *http.ServeMux) {
	r := func(pattern string, h httpapi.HandlerFunc) {
		mux.Handle(pattern, httpapi.RequireActive(httpapi.Handle(func(w http.ResponseWriter, r *http.Request) error {
			id := httpapi.IdentityFrom(r.Context())
			if id == nil || !id.Principal.IsSuperAdmin() {
				return apperr.ErrForbidden
			}
			return h(w, r)
		})))
	}
	r("GET /api/v1/updater/status", a.status)
	r("POST /api/v1/updater/request", a.request)
}

// Attempt mirrors the updater's attempt in status.json.
type Attempt struct {
	ID      string     `json:"id"`
	Action  string     `json:"action"`
	By      string     `json:"by"`
	From    string     `json:"from,omitempty"`
	To      string     `json:"to,omitempty"`
	Step    string     `json:"step"`
	Result  string     `json:"result"`
	Reason  string     `json:"reason,omitempty"`
	Started time.Time  `json:"started"`
	Ended   *time.Time `json:"ended,omitempty"`
}

// Rollback mirrors the rollback a confirmed upgrade offers.
type Rollback struct {
	To    string    `json:"to"`
	Since time.Time `json:"since"`
	Until time.Time `json:"until"`
}

// NeedsRoom mirrors a version that ran out of room.
type NeedsRoom struct {
	Version string `json:"version"`
	Short   int64  `json:"short"`
	Path    string `json:"path"`
}

// CutShort mirrors a version's attempts cut short.
type CutShort struct {
	Version string `json:"version"`
	Times   int    `json:"times"`
	Last    string `json:"last"`
}

// Response is the deployment page's data.
type Response struct {
	// Installed is false when the updater has written no status.
	Installed bool `json:"installed"`
	// Held: the hold file exists, so the server answers its health check
	// and nothing else.
	Held bool `json:"held"`
	// Version is this server's own version.
	Version string `json:"version"`
	// RequestsEnabled: the console can ask the updater for things.
	RequestsEnabled bool       `json:"requestsEnabled"`
	Running         string     `json:"running,omitempty"`
	Previous        string     `json:"previous,omitempty"`
	Channel         string     `json:"channel,omitempty"`
	Attempt         *Attempt   `json:"attempt,omitempty"`
	Rollback        *Rollback  `json:"rollback,omitempty"`
	NeedsRoom       *NeedsRoom `json:"needsRoom,omitempty"`
	CutShort        *CutShort  `json:"cutShort,omitempty"`
	Updated         *time.Time `json:"updated,omitempty"`
}

type statusJSON struct {
	Running   string     `json:"running"`
	Previous  string     `json:"previous"`
	Channel   string     `json:"channel"`
	Attempt   *Attempt   `json:"attempt"`
	Rollback  *Rollback  `json:"rollback"`
	NeedsRoom *NeedsRoom `json:"needsRoom"`
	CutShort  *CutShort  `json:"cutShort"`
	Updated   time.Time  `json:"updated"`
}

func (a *API) status(w http.ResponseWriter, _ *http.Request) error {
	out := Response{Version: a.version, RequestsEnabled: a.requestsAvailable()}
	if _, err := os.Lstat(filepath.Join(a.statusDir, holdFile)); err == nil {
		out.Held = true
	}
	f, err := os.Open(filepath.Join(a.statusDir, statusFile)) //nolint:gosec // the configured status directory
	switch {
	case errors.Is(err, fs.ErrNotExist):
		httpapi.WriteJSON(w, http.StatusOK, out)
		return nil
	case err != nil:
		return err
	}
	defer func() { _ = f.Close() }()
	data, err := io.ReadAll(io.LimitReader(f, maxStatusSize))
	if err != nil {
		return err
	}
	var s statusJSON
	if err := json.Unmarshal(data, &s); err != nil {
		return fmt.Errorf("updater status: %w", err)
	}
	out.Installed = true
	out.Running, out.Previous, out.Channel = s.Running, s.Previous, s.Channel
	out.Attempt, out.Rollback, out.NeedsRoom, out.CutShort = s.Attempt, s.Rollback, s.NeedsRoom, s.CutShort
	if !s.Updated.IsZero() {
		out.Updated = &s.Updated
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

func (a *API) requestsAvailable() bool {
	if a.requestsDir == "" {
		return false
	}
	st, err := os.Stat(a.requestsDir)
	return err == nil && st.IsDir()
}

var versionPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._+-]{0,63}$`)

type requestBody struct {
	Action  string `json:"action"`
	Version string `json:"version"`
}

// fileRequest is what the updater reads from its requests directory.
type fileRequest struct {
	ID      string `json:"id"`
	Action  string `json:"action"`
	Version string `json:"version"`
	By      string `json:"by"`
}

func (a *API) request(w http.ResponseWriter, r *http.Request) error {
	var body requestBody
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&body); err != nil {
		return &httpapi.Error{Status: http.StatusBadRequest, Code: "invalid_request", Message: "The request is not valid JSON."}
	}
	if body.Action != "upgrade" && body.Action != "rollback" {
		return &httpapi.Error{Status: http.StatusBadRequest, Code: "invalid_action", Message: `The action must be "upgrade" or "rollback".`}
	}
	if body.Version != "" && !versionPattern.MatchString(body.Version) {
		return &httpapi.Error{Status: http.StatusBadRequest, Code: "invalid_version", Message: "The version is not a valid version string."}
	}
	if !a.requestsAvailable() {
		return &httpapi.Error{Status: http.StatusNotFound, Code: "updater_requests_unavailable",
			Message: "The updater's request directory is not configured"}
	}
	actor := httpapi.Actor(r)
	id := uuid.NewString()
	req := fileRequest{ID: id, Action: body.Action, Version: body.Version, By: actor.Label}
	if err := writeAtomic(filepath.Join(a.requestsDir, id+".json"), req); err != nil {
		return err
	}
	if a.audit != nil {
		if err := a.audit.Record(r.Context(), audit.Event{
			Actor: actor, Action: "updater." + body.Action + "_requested", TargetType: "deployment", TargetID: id,
			Outcome: audit.Success, Details: map[string]any{"version": body.Version},
		}); err != nil {
			return err
		}
	}
	httpapi.WriteJSON(w, http.StatusAccepted, map[string]string{"id": id})
	return nil
}

// writeAtomic writes v as JSON to path: a temporary file beside it, synced,
// then renamed into place, so the updater never reads half a request. The
// temporary name does not end in .json.
func writeAtomic(path string, v any) (err error) {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	suffix := make([]byte, 6)
	_, _ = rand.Read(suffix)
	tmp := fmt.Sprintf("%s.%x.tmp", path, suffix)
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644) //nolint:gosec // root's updater reads it
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			_ = os.Remove(tmp)
		}
	}()
	if _, err = f.Write(data); err != nil {
		_ = f.Close()
		return err
	}
	if err = f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	if err = f.Close(); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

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
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

const (
	statusFile   = "status.json"
	holdFile     = "hold"
	requestFile  = "request.json"
	releasesFile = "releases.json"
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
	stepUp      StepUp
	now         func() time.Time
	// live reads the values the rollback guards compare (ADR-0052); nil
	// when the server cannot.
	live func(context.Context) (Guards, error)
}

// StepUp is the session's step-up check (ADR-0055); Sessions implements it.
type StepUp interface{ StepUp(*http.Request) error }

// New builds the API. requestsDir is empty when requests are not configured.
// An upgrade or a rollback needs the step-up.
func New(statusDir, requestsDir, version string, a Auditor, s StepUp) *API {
	return &API{statusDir: statusDir, requestsDir: requestsDir, version: version, audit: a, stepUp: s, now: time.Now}
}

// WithGuards gives the API the live values of the rollback guards, so that
// the page hides Roll back, with the reason, and a request is refused at once
// when the rollback would strand agents (ADR-0052, "Rollback guards").
func (a *API) WithGuards(live func(context.Context) (Guards, error)) *API {
	a.live = live
	return a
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

// Rollback mirrors the rollback a confirmed upgrade offers. Guards is what the
// backup recorded; Blocked, set by this server, says why a rollback would
// strand agents.
type Rollback struct {
	To      string    `json:"to"`
	Since   time.Time `json:"since"`
	Until   time.Time `json:"until"`
	Guards  *Guards   `json:"guards,omitempty"`
	Blocked []string  `json:"blocked,omitempty"`
}

// Guards mirrors the values the updater's rollback guards compare: the job
// key's generation, the name move's and the certificate authority's. A nil
// value is unknown.
type Guards struct {
	JobKey    *int64 `json:"jobKeyGeneration"`
	Move      *int64 `json:"moveGeneration"`
	Authority *int64 `json:"authorityGeneration"`
}

// The baselines: the values of a database in which nothing of the kind has
// happened.
const (
	baseJobKey    = 1
	baseMove      = 0
	baseAuthority = 0
)

// Blocked lists the reasons a rollback to a backup that recorded b would
// strand agents, given the live values: each value above the backup's, and a
// value the backup could not record above its baseline. The updater decides
// the same way (updater/internal/host/guards.go) and has the last word.
func (b Guards) Blocked(live Guards) []string {
	var out []string
	check := func(name, what string, backup, now *int64, base int64) {
		switch {
		case now == nil:
			out = append(out, "EasyRMM cannot tell "+what+", so it cannot tell whether restoring would strand agents.")
		case backup == nil && *now > base:
			out = append(out, "The backup does not say "+what+", and "+name+" has changed since the install began, so restoring it could strand agents.")
		case backup != nil && *now > *backup:
			out = append(out, name)
		}
	}
	check("Agents moved to a signing key made after this backup; restoring it would leave them unable to accept anything from the server.",
		"which signing key agents use", b.JobKey, live.JobKey, baseJobKey)
	check("Agents moved to a new address after this backup; restoring it would leave them unable to reach the server.",
		"which address agents use", b.Move, live.Move, baseMove)
	check("Agents were moved to a new certificate authority after this backup; restoring it would leave them unable to trust the server.",
		"which certificate authority agents use", b.Authority, live.Authority, baseAuthority)
	return out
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

// RequestReport mirrors request.json: what became of the last request.
type RequestReport struct {
	ID      string    `json:"id"`
	Action  string    `json:"action"`
	Version string    `json:"version,omitempty"`
	By      string    `json:"by"`
	State   string    `json:"state"` // waiting, refused or done
	Reason  string    `json:"reason,omitempty"`
	At      time.Time `json:"at"`
}

// Release mirrors a version of releases.json.
type Release struct {
	Version  string `json:"version"`
	Kind     string `json:"kind"`
	Relation string `json:"relation"` // newer, running or older
	Verified bool   `json:"verified"`
	Problem  string `json:"problem,omitempty"`
	Commit   string `json:"commit,omitempty"`
	Notes    string `json:"notes,omitempty"`
	Failed   bool   `json:"failed,omitempty"`
	Stop     string `json:"stop,omitempty"`
}

// Releases mirrors releases.json: what the channel offers, as the updater
// last saw it.
type Releases struct {
	Checked  time.Time `json:"checked"`
	Channel  string    `json:"channel"`
	Running  string    `json:"running,omitempty"`
	Releases []Release `json:"releases"`
	Error    string    `json:"error,omitempty"`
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
	// Request is what became of the console's last request; Releases what
	// the channel offers.
	Request  *RequestReport `json:"request,omitempty"`
	Releases *Releases      `json:"releases,omitempty"`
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

// readJSON reads one of the updater's files into v; false when it is not
// there, or is not what the updater writes (the page then shows nothing of it).
func (a *API) readJSON(name string, v any) bool {
	f, err := os.Open(filepath.Join(a.statusDir, name)) //nolint:gosec // the configured status directory
	if err != nil {
		return false
	}
	defer func() { _ = f.Close() }()
	data, err := io.ReadAll(io.LimitReader(f, maxStatusSize))
	return err == nil && json.Unmarshal(data, v) == nil
}

func (a *API) status(w http.ResponseWriter, r *http.Request) error {
	ctx := r.Context()
	out := Response{Version: a.version, RequestsEnabled: a.requestsAvailable()}
	var rep RequestReport
	if a.readJSON(requestFile, &rep) {
		out.Request = &rep
	}
	var rel Releases
	if a.readJSON(releasesFile, &rel) {
		if rel.Releases == nil {
			rel.Releases = []Release{}
		}
		out.Releases = &rel
	}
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
	if s.Rollback != nil {
		s.Rollback.Blocked = a.rollbackBlocked(ctx, s.Rollback)
	}
	if !s.Updated.IsZero() {
		out.Updated = &s.Updated
	}
	httpapi.WriteJSON(w, http.StatusOK, out)
	return nil
}

// rollbackBlocked is why a rollback to the backup rp describes would strand
// agents, empty when it would not. A backup from before the guards, whose
// status has no record, has every value unknown.
func (a *API) rollbackBlocked(ctx context.Context, rp *Rollback) []string {
	if a.live == nil {
		return nil
	}
	var b Guards
	if rp.Guards != nil {
		b = *rp.Guards
	}
	live, err := a.live(ctx)
	if err != nil {
		return []string{"EasyRMM cannot read what agents have moved to, so it cannot tell whether restoring would strand them."}
	}
	return b.Blocked(live)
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
	Version string `json:"version,omitempty"`
	By      string `json:"by"`
}

// A request waiting for the updater is not asked for again: a second upgrade
// would queue behind the first.
const requestStaleAfter = 3 * time.Hour

func (a *API) request(w http.ResponseWriter, r *http.Request) error {
	var body requestBody
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&body); err != nil {
		return &httpapi.Error{Status: http.StatusBadRequest, Code: "invalid_request", Message: "The request is not valid JSON."}
	}
	switch body.Action {
	case "upgrade", "rollback", "check":
	default:
		return &httpapi.Error{Status: http.StatusBadRequest, Code: "invalid_action", Message: `The action must be "upgrade", "rollback" or "check".`}
	}
	if body.Action == "upgrade" && body.Version == "" {
		return &httpapi.Error{Status: http.StatusBadRequest, Code: "invalid_version", Message: "Choose the version to upgrade to."}
	}
	if body.Action != "upgrade" && body.Version != "" {
		return &httpapi.Error{Status: http.StatusBadRequest, Code: "invalid_version", Message: "This request takes no version."}
	}
	if body.Version != "" && !versionPattern.MatchString(body.Version) {
		return &httpapi.Error{Status: http.StatusBadRequest, Code: "invalid_version", Message: "The version is not a valid version string."}
	}
	if !a.requestsAvailable() {
		return &httpapi.Error{Status: http.StatusNotFound, Code: "updater_requests_unavailable",
			Message: "The updater's request directory is not configured"}
	}
	if body.Action != "check" {
		if err := a.stepUp.StepUp(r); err != nil {
			return err
		}
		if err := a.admit(r.Context(), body); err != nil {
			return err
		}
	}
	actor := httpapi.Actor(r)
	id := uuid.NewString()
	req := fileRequest{ID: id, Action: body.Action, Version: body.Version, By: actor.Label}
	if err := writeAtomic(filepath.Join(a.requestsDir, id+".json"), req); err != nil {
		return err
	}
	if a.audit != nil && body.Action != "check" {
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

func conflict(code, msg string) error {
	return &httpapi.Error{Status: http.StatusConflict, Code: code, Message: msg}
}

// admit refuses an upgrade or a rollback the page would not have offered. The
// updater checks everything again; this keeps a refused request from waiting
// in a directory and says why at once.
func (a *API) admit(ctx context.Context, body requestBody) error {
	if _, err := os.Lstat(filepath.Join(a.statusDir, holdFile)); err == nil {
		return conflict("updater_held", "EasyRMM is being upgraded. Wait for it to finish.")
	}
	var st statusJSON
	if !a.readJSON(statusFile, &st) {
		return conflict("updater_not_installed", "The host updater has not reported yet, so it cannot be asked.")
	}
	if st.Attempt != nil && st.Attempt.Result == "running" {
		return conflict("updater_busy", "An upgrade or a rollback is under way. Wait for its result.")
	}
	var rep RequestReport
	if a.readJSON(requestFile, &rep) && rep.State == "waiting" && rep.Action != "check" && a.now().Sub(rep.At) < requestStaleAfter {
		return conflict("updater_request_waiting", "A request is already waiting for the updater.")
	}
	if body.Action == "rollback" {
		if st.Rollback == nil || !a.now().Before(st.Rollback.Until) {
			return conflict("updater_no_rollback", "There is no upgrade to roll back, or its 24 hours are over.")
		}
		// The host can override this with --strand-agents; the console never.
		if why := a.rollbackBlocked(ctx, st.Rollback); len(why) > 0 {
			return conflict("updater_rollback_strands_agents", strings.Join(why, " ")+" Roll back on the host with --strand-agents only if you accept that.")
		}
		return nil
	}
	var rel Releases
	if !a.readJSON(releasesFile, &rel) {
		return conflict("updater_no_releases", "The updater has not listed the releases yet. Check for updates first.")
	}
	for _, v := range rel.Releases {
		if v.Version != body.Version {
			continue
		}
		switch {
		case !v.Verified:
			return conflict("updater_unverified", "That version could not be verified, so it will not be installed.")
		case v.Relation != "newer":
			return conflict("updater_not_newer", "That version is not newer than the one that runs. Versions never go down; Roll back restores the one before.")
		}
		return nil
	}
	return conflict("updater_unknown_version", "That version is not in the list of releases. Check for updates and try again.")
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

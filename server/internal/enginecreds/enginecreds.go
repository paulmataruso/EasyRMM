// Package enginecreds replaces the patching engine's credentials from the
// console (ADR-0057, "Amended 2026-12-03"): the statements key, which lives
// in the deployment's .env, and the engine's key ring, a directory of the
// engine's own volume. The server holds neither, so it leaves a request for
// the host updater (ADR-0052), which carries it out as root, keeps what it
// replaces until the operator finishes or rolls back, and reports the result
// in its status directory. The server never sees either secret.
package enginecreds

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
)

// What a request asks for.
const (
	OpReplace  = "replace"
	OpRollback = "rollback"
	OpFinish   = "finish"
)

// Results the updater reports.
const (
	ResultRunning    = "running"
	ResultReplaced   = "replaced"
	ResultFailed     = "failed"
	ResultRolledBack = "rolled-back"
	ResultFinished   = "finished"
)

const (
	statusFile = "engine-credentials.json"
	// action is the request action the updater acts on.
	action = "engine-credentials"
	// maxStatusSize bounds what the server reads of the status file.
	maxStatusSize = 1 << 16
	// staleAfter is how long a report of a run in progress blocks a new request:
	// a run the updater did not end was killed, and the next request puts it back.
	staleAfter = 30 * time.Minute
)

// Errors of a request.
var (
	ErrUnavailable = apperr.Conflict("engine_credentials_unavailable",
		"The host updater is not set up to take requests from the console. Run setup.sh as root on the host once, to install it.")
	ErrNothingChosen = apperr.Invalid("engine_credentials_nothing", "Choose the statements key, the key ring, or both.")
	ErrNotFinished   = apperr.Conflict("engine_credentials_not_finished", "The last replacement is not finished. Finish it or roll it back first.")
	ErrNothingKept   = apperr.Conflict("engine_credentials_nothing_kept", "No replacement is waiting to be finished or rolled back.")
	ErrBusy          = apperr.Conflict("engine_credentials_busy", "A replacement is under way. Wait for its result.")
)

// Auditor records audit events.
type Auditor interface {
	Record(ctx context.Context, e audit.Event) error
}

// Service files the requests and reads the results.
type Service struct {
	statusDir, requestsDir string
	audit                  Auditor
}

// New builds the service. requestsDir is empty when the updater takes no
// requests (the deployment does not mount the directory).
func New(statusDir, requestsDir string, a Auditor) *Service {
	return &Service{statusDir: statusDir, requestsDir: requestsDir, audit: a}
}

// Result mirrors what the updater writes: no secret, no path.
type Result struct {
	ID         string     `json:"id"`
	Op         string     `json:"op"`
	By         string     `json:"by"`
	Statements bool       `json:"statements"`
	KeyRing    bool       `json:"keyRing"`
	Step       string     `json:"step"`
	Result     string     `json:"result"`
	Reason     string     `json:"reason,omitempty"`
	Started    time.Time  `json:"started"`
	Ended      *time.Time `json:"ended,omitempty"`
	// Kept: the old credentials are still on the host, so Finish and
	// Rollback are possible.
	Kept bool `json:"kept"`
}

// Status is what the console shows.
type Status struct {
	// Available: the updater takes requests from the console.
	Available bool
	// Last is the updater's report of the last request it acted on; nil
	// when it has acted on none.
	Last *Result
}

func (s *Service) available() bool {
	if s.requestsDir == "" {
		return false
	}
	fi, err := os.Stat(s.requestsDir)
	return err == nil && fi.IsDir()
}

// Status reads the updater's report.
func (s *Service) Status() (Status, error) {
	st := Status{Available: s.available()}
	f, err := os.Open(filepath.Join(s.statusDir, statusFile))
	if errors.Is(err, fs.ErrNotExist) {
		return st, nil
	}
	if err != nil {
		return st, err
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxStatusSize))
	if err != nil {
		return st, err
	}
	var r Result
	if err := json.Unmarshal(data, &r); err != nil {
		return st, fmt.Errorf("the updater's report of the engine's credentials: %w", err)
	}
	st.Last = &r
	return st, nil
}

// Request files a request for the updater and audits it. It returns the
// request's id, which the updater's report carries once it acts.
func (s *Service) Request(ctx context.Context, by audit.Actor, op string, statements, keyRing bool) (string, error) {
	if op == OpReplace && !statements && !keyRing {
		return "", ErrNothingChosen
	}
	if !s.available() {
		return "", ErrUnavailable
	}
	st, err := s.Status()
	if err != nil {
		return "", err
	}
	kept := st.Last != nil && st.Last.Kept
	switch {
	case st.Last != nil && st.Last.Result == ResultRunning && time.Since(st.Last.Started) < staleAfter:
		return "", ErrBusy
	case op == OpReplace && kept:
		return "", ErrNotFinished
	case op != OpReplace && !kept:
		return "", ErrNothingKept
	}
	id := uuid.NewString()
	req := struct {
		ID         string `json:"id"`
		Action     string `json:"action"`
		Op         string `json:"op"`
		Statements bool   `json:"statements"`
		KeyRing    bool   `json:"keyRing"`
		By         string `json:"by"`
	}{id, action, op, statements, keyRing, by.Label}
	if err := writeAtomic(filepath.Join(s.requestsDir, id+".json"), req); err != nil {
		return "", err
	}
	if s.audit != nil {
		if err := s.audit.Record(ctx, audit.Event{
			Actor: by, Action: "patching.engine_credentials_" + op, TargetType: "patching_engine", TargetID: id,
			Outcome: audit.Success, Details: map[string]any{"statements": statements, "keyRing": keyRing},
		}); err != nil {
			return "", err
		}
	}
	return id, nil
}

// writeAtomic writes v as JSON to path: a temporary file beside it, synced,
// then renamed into place, so the updater never reads half a request. The
// temporary name ends in .tmp, which the updater leaves alone.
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

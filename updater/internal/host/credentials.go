package host

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

// Replacing the patching engine's credentials from the console (ADR-0057,
// "Amended 2026-12-03"): the statements key, EASYRMM_PATCHING_KEY in .env,
// which the server and the engine's API read at start, and the engine's key
// ring, the directory <data root>/easypatch/keys, which the engine's API
// fills with a new ring at its next start when it is empty. The server holds
// neither, so the console files a request and the updater, which runs as
// root on the host, does it, the way an upgrade is done: it keeps what it
// replaces, recreates the three containers, checks they are healthy, and
// puts the old ones back when they are not. What it replaces stays on the
// host until the operator finishes or rolls back.

// Operations of an EngineRequest.
const (
	EngineReplace  = "replace"
	EngineRollback = "rollback"
	EngineFinish   = "finish"
)

// Results of the replacement, in EngineCredentials.Result.
const (
	// EngineRunning: the replacement is under way, or was cut short.
	EngineRunning = "running"
	// EngineReplaced: done; what was replaced is kept until Finish or Rollback.
	EngineReplaced = "replaced"
	// EngineFailed: it failed and the old credentials are back.
	EngineFailed = "failed"
	// EngineRolledBack: the operator put the old credentials back.
	EngineRolledBack = "rolled-back"
	// EngineFinished: the old credentials were deleted.
	EngineFinished = "finished"
)

// engineServices are the containers that read what is replaced: the server
// and the engine's API read the statements key, the API makes the ring and
// the worker reads it.
var engineServices = []string{"server", "easypatch-api", "easypatch-worker"}

// engineTimeout is how long the recreated containers have to turn healthy.
const engineTimeout = 10 * time.Minute

// engineRecordFile is the updater's own record, in its state directory, and
// engineStatusFile the part of it the console sees, in the status directory.
const (
	engineRecordFile = "engine-credentials.json"
	engineSavedDir   = "engine-credentials"
)

// EngineRequest is what the console asked for.
type EngineRequest struct {
	ID string `json:"id"`
	// Action is EngineAction in the file the console writes.
	Action string `json:"action"`
	// Op is EngineReplace, EngineRollback or EngineFinish.
	Op string `json:"op"`
	// Statements and KeyRing choose what a replace replaces.
	Statements bool   `json:"statements"`
	KeyRing    bool   `json:"keyRing"`
	By         string `json:"by"`
}

// EngineCredentials is the record of the last replacement. It holds no secret:
// the old .env is a file of the state directory, and the old ring a directory
// beside the new one.
type EngineCredentials struct {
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
	// Kept says the old credentials are still on the host: Finish or
	// Rollback is possible.
	Kept bool `json:"kept"`

	// The copies the record points at, for the updater's own use.
	EnvCopy string `json:"envCopy,omitempty"`
	OldRing string `json:"oldRing,omitempty"`
	// NoRing is true when the engine had no ring directory to move aside.
	NoRing bool `json:"noRing,omitempty"`
}

// engineStatus is what the console reads: the record without its paths.
type engineStatus struct {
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
	Kept       bool       `json:"kept"`
}

var requestIDRE = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

// Check says why a request is not one the updater acts on.
func (r EngineRequest) Check() error {
	switch {
	case !requestIDRE.MatchString(r.ID):
		return errors.New("the request has no valid id")
	case r.Op != EngineReplace && r.Op != EngineRollback && r.Op != EngineFinish:
		return fmt.Errorf("the operation %q is not replace, rollback or finish", r.Op)
	case r.Op == EngineReplace && !r.Statements && !r.KeyRing:
		return errors.New("a replacement names neither the statements key nor the key ring")
	case len(r.By) > 200 || strings.ContainsAny(r.By, "\n\r"):
		return errors.New("the request's author is not a name")
	}
	return nil
}

func (u *Updater) engineRecordPath() string { return filepath.Join(u.StateDir, engineRecordFile) }

func (u *Updater) loadEngine() (*EngineCredentials, error) {
	data, err := readOwnFile(u.engineRecordPath(), 1<<20)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var rec EngineCredentials
	if err := json.Unmarshal(data, &rec); err != nil {
		return nil, fmt.Errorf("%s: %w", u.engineRecordPath(), err)
	}
	return &rec, nil
}

// saveEngine writes the record and its public view, and returns an error
// the caller must not ignore before it changes anything.
func (u *Updater) saveEngine(d *deployment, rec *EngineCredentials) error {
	data, err := json.MarshalIndent(rec, "", "  ")
	if err != nil {
		return err
	}
	if err := writeFileAtomic(u.engineRecordPath(), append(data, '\n'), 0o600); err != nil {
		return err
	}
	view, err := json.MarshalIndent(engineStatus{
		ID: rec.ID, Op: rec.Op, By: rec.By, Statements: rec.Statements, KeyRing: rec.KeyRing, Step: rec.Step,
		Result: rec.Result, Reason: rec.Reason, Started: rec.Started, Ended: rec.Ended, Kept: rec.Kept,
	}, "", "  ")
	if err != nil {
		return err
	}
	dir := statusDirOf(d.dataRoot)
	if err := dir.ensure(); err != nil {
		return err
	}
	return writeFileAtomic(dir.path(engineRecordFile), append(view, '\n'), 0o644)
}

func (u *Updater) engineStep(d *deployment, rec *EngineCredentials, step string) error {
	rec.Step = step
	return u.saveEngine(d, rec)
}

func (u *Updater) engineEnd(d *deployment, rec *EngineCredentials, result string, cause error) {
	now := u.now()
	rec.Result, rec.Ended = result, &now
	if cause != nil {
		rec.Reason = cause.Error()
	}
	if err := u.saveEngine(d, rec); err != nil {
		u.Log.Error("could not record the end of the credentials' replacement", "error", err)
	}
}

// ReplaceEngineCredentials carries out one request of the console. It takes
// the updater's lock, refuses while an upgrade attempt is unfinished, and
// records every step, so that a run that is killed is put back by the next.
func (u *Updater) ReplaceEngineCredentials(ctx context.Context, req EngineRequest) error {
	if err := req.Check(); err != nil {
		return err
	}
	unlock, err := u.lock()
	if err != nil {
		return err
	}
	defer unlock()
	st, err := loadState(u.StateDir)
	if err != nil {
		return err
	}
	if note, err := u.settle(ctx, st, req.By, false); err != nil {
		return err
	} else if note != "" {
		return fmt.Errorf("%s; nothing else was done: ask again", note)
	}
	if a := st.Attempt; a != nil && (a.Result == ResultRunning || a.unresolved()) {
		return fmt.Errorf("the last upgrade attempt ended %s: see easyrmm-updater status", a.Result)
	}
	if err := u.Docker.CheckDaemon(ctx); err != nil {
		return err
	}
	d, err := u.openDeployment()
	if err != nil {
		return err
	}
	prev, err := u.loadEngine()
	if err != nil {
		return err
	}
	if prev != nil && prev.Result == EngineRunning {
		// A run was killed between its first change and its end.
		u.Log.Warn("an earlier replacement of the engine's credentials was cut short; putting the old ones back", "id", prev.ID)
		err := u.engineRestore(ctx, d, prev)
		u.engineEnd(d, prev, EngineFailed, errors.New("cut short; the old credentials were put back"))
		if err != nil {
			return err
		}
		prev.Kept = false
	}
	switch req.Op {
	case EngineReplace:
		if prev != nil && prev.Kept {
			return errors.New("the last replacement is not finished: finish it or roll it back first")
		}
		return u.engineReplace(ctx, d, req)
	case EngineRollback:
		if prev == nil || !prev.Kept {
			return errors.New("no replacement is waiting to be rolled back")
		}
		rec := *prev
		rec.ID, rec.Op, rec.By, rec.Result, rec.Reason, rec.Ended, rec.Started = req.ID, req.Op, req.By, EngineRunning, "", nil, u.now()
		if err := u.engineStep(d, &rec, "restoring"); err != nil {
			return err
		}
		if err := u.engineRestore(ctx, d, &rec); err != nil {
			u.engineEnd(d, &rec, EngineFailed, err)
			return err
		}
		rec.Kept = false
		u.engineEnd(d, &rec, EngineRolledBack, nil)
		return nil
	default:
		if prev == nil || !prev.Kept {
			return errors.New("no replacement is waiting to be finished")
		}
		rec := *prev
		rec.ID, rec.Op, rec.By, rec.Result, rec.Reason, rec.Ended, rec.Started = req.ID, req.Op, req.By, EngineRunning, "", nil, u.now()
		if err := u.engineStep(d, &rec, "deleting the old credentials"); err != nil {
			return err
		}
		if err := u.engineDeleteOld(&rec); err != nil {
			u.engineEnd(d, &rec, EngineFailed, err)
			return err
		}
		rec.Kept = false
		u.engineEnd(d, &rec, EngineFinished, nil)
		return nil
	}
}

func (u *Updater) enginePaths(d *deployment, id string) (ring, ringAside, envCopy string) {
	ring = filepath.Join(d.dataRoot, "easypatch", "keys")
	return ring, ring + ".replaced-" + id, filepath.Join(u.StateDir, engineSavedDir, "env."+id)
}

func (u *Updater) engineReplace(ctx context.Context, d *deployment, req EngineRequest) error {
	ring, aside, envCopy := u.enginePaths(d, req.ID)
	rec := &EngineCredentials{
		ID: req.ID, Op: req.Op, By: req.By, Statements: req.Statements, KeyRing: req.KeyRing,
		Result: EngineRunning, Started: u.now(), Kept: true,
	}
	if req.Statements {
		rec.EnvCopy = envCopy
	}
	if req.KeyRing {
		rec.OldRing = aside
	}
	if err := u.engineStep(d, rec, "keeping the old credentials"); err != nil {
		return err
	}
	if req.Statements {
		if err := ensureRootDir(filepath.Join(u.StateDir, engineSavedDir), 0o700); err != nil {
			u.engineEnd(d, rec, EngineFailed, err)
			return err
		}
		if err := writeFileAtomic(envCopy, d.env, 0o600); err != nil {
			u.engineEnd(d, rec, EngineFailed, err)
			return err
		}
	}
	fail := func(step string, cause error) error {
		err := fmt.Errorf("%s: %w", step, cause)
		rec.Reason = err.Error()
		if rerr := u.engineRestore(ctx, d, rec); rerr != nil {
			u.engineEnd(d, rec, EngineFailed, fmt.Errorf("%w; putting the old credentials back failed too: %w", err, rerr))
			return rerr
		}
		rec.Kept = false
		u.engineEnd(d, rec, EngineFailed, fmt.Errorf("%w; the old credentials are back", err))
		return err
	}
	if req.KeyRing {
		if err := u.engineStep(d, rec, "moving the key ring aside"); err != nil {
			return fail("recording", err)
		}
		if err := moveRingAside(ring, aside); err != nil {
			if errors.Is(err, fs.ErrNotExist) {
				rec.NoRing = true
			} else {
				return fail("moving the key ring aside", err)
			}
		}
	}
	if req.Statements {
		if err := u.engineStep(d, rec, "writing the new statements key"); err != nil {
			return fail("recording", err)
		}
		key, err := newStatementsKey()
		if err != nil {
			return fail("making the key", err)
		}
		env, err := setEnv(d.env, "EASYRMM_PATCHING_KEY", key)
		if err != nil {
			return fail("writing .env", err)
		}
		if err := writeFileAtomic(filepath.Join(d.dir, ".env"), env, 0o600); err != nil {
			return fail("writing .env", err)
		}
	}
	if err := u.engineStep(d, rec, "restarting the server and the engine"); err != nil {
		return fail("recording", err)
	}
	if err := u.Docker.Recreate(ctx, d.dir, engineTimeout, engineServices...); err != nil {
		return fail("restarting the server and the engine", err)
	}
	u.engineEnd(d, rec, EngineReplaced, nil)
	return nil
}

// engineRestore puts the old credentials back, as far as the record says they
// were taken, and recreates the containers. It is safe to repeat.
func (u *Updater) engineRestore(ctx context.Context, d *deployment, rec *EngineCredentials) error {
	ring, _, _ := u.enginePaths(d, rec.ID)
	if rec.EnvCopy != "" {
		old, err := readOwnFile(rec.EnvCopy, maxEnvBytes)
		switch {
		case err == nil:
			if err := writeFileAtomic(filepath.Join(d.dir, ".env"), old, 0o600); err != nil {
				return fmt.Errorf("putting .env back: %w", err)
			}
		case !errors.Is(err, fs.ErrNotExist):
			return fmt.Errorf("reading the kept .env: %w", err)
		}
	}
	if rec.OldRing != "" {
		if err := putRingBack(ring, rec.OldRing, rec.NoRing); err != nil {
			return fmt.Errorf("putting the key ring back: %w", err)
		}
	}
	if err := u.Docker.Recreate(ctx, d.dir, engineTimeout, engineServices...); err != nil {
		return fmt.Errorf("restarting with the old credentials: %w", err)
	}
	return u.engineDeleteOld(rec)
}

// engineDeleteOld removes what the replacement kept.
func (u *Updater) engineDeleteOld(rec *EngineCredentials) error {
	if rec.EnvCopy != "" {
		if err := os.Remove(rec.EnvCopy); err != nil && !errors.Is(err, fs.ErrNotExist) {
			return err
		}
	}
	if rec.OldRing != "" {
		if err := os.RemoveAll(rec.OldRing); err != nil {
			return err
		}
	}
	return nil
}

// newStatementsKey is 33 random bytes in base64: 44 characters with no
// padding, which .env holds unquoted and the engine reads as base64 of at
// least 32 bytes.
func newStatementsKey() (string, error) {
	b := make([]byte, 33)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(b), nil
}

// moveRingAside renames the engine's key ring directory to aside and makes an
// empty one in its place with the same owner and mode, which the engine's
// user can write. fs.ErrNotExist when there was no ring.
func moveRingAside(ring, aside string) error {
	fi, err := os.Lstat(ring)
	if err != nil {
		return err
	}
	if !fi.IsDir() {
		return fmt.Errorf("%s is not a directory", ring)
	}
	if _, err := os.Lstat(aside); err == nil {
		return fmt.Errorf("%s exists already", aside)
	}
	if err := os.Rename(ring, aside); err != nil {
		return err
	}
	if err := os.Mkdir(ring, 0o700); err != nil {
		return err
	}
	if st, ok := fi.Sys().(*syscall.Stat_t); ok {
		if err := os.Chown(ring, int(st.Uid), int(st.Gid)); err != nil {
			return err
		}
	}
	return os.Chmod(ring, fi.Mode().Perm())
}

// putRingBack removes the ring the engine made and renames the old one back.
// A ring that was never moved (aside missing) is left alone; noRing says
// there was none, so the one now there is removed.
func putRingBack(ring, aside string, noRing bool) error {
	if _, err := os.Lstat(aside); errors.Is(err, fs.ErrNotExist) {
		if noRing {
			return os.RemoveAll(ring)
		}
		return nil // never moved, or already put back
	}
	if err := os.RemoveAll(ring); err != nil {
		return err
	}
	return os.Rename(aside, ring)
}

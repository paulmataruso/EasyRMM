package host

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

// The console's requests (ADR-0052, "What the server sees and can ask"):
// <data root>/updater/requests/, a directory the server can write. A request
// is one regular file named *.json, owned by the directory's owner (the
// server's user), of at most maxRequestBytes, opened without following links.
// The updater removes every entry it looks at; names that end in .tmp are the
// server still writing and are left. The requests acted on are the
// replacement of the engine's credentials and, ADR-0052's feature 4b, an
// upgrade, a rollback and a fresh look at the channel (requests_console.go).

// maxRequestBytes bounds a request; staleTemp is how long a temporary file
// may stay before the updater removes it, so that the path unit stops
// starting the updater for it.
const (
	maxRequestBytes = 1024
	staleTemp       = 5 * time.Minute
)

// requestKind is the field that names what a request asks for.
type requestKind struct {
	Action string `json:"action"`
}

// EngineAction is the request action for the engine's credentials.
const EngineAction = "engine-credentials"

// ProcessRequests carries out the requests the console left, and returns the
// first error after trying them all.
func (u *Updater) ProcessRequests(ctx context.Context) error {
	d, err := u.openDeployment()
	if err != nil {
		return err
	}
	dir := filepath.Join(d.dataRoot, "updater", "requests")
	fi, err := os.Lstat(dir)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	owner, ok := fi.Sys().(*syscall.Stat_t)
	if !fi.IsDir() || !ok {
		return fmt.Errorf("%s is not a directory", dir)
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return err
	}
	var first error
	for _, e := range entries {
		name := e.Name()
		path := filepath.Join(dir, name)
		if strings.HasSuffix(name, ".tmp") {
			// The server is still writing it, unless it was left behind.
			if info, err := e.Info(); err == nil && u.now().Sub(info.ModTime()) > staleTemp {
				_ = os.RemoveAll(path)
			}
			continue
		}
		data, why := readRequest(path, owner.Uid)
		consumed := false
		consume := func() {
			if consumed {
				return
			}
			consumed = true
			if rerr := os.RemoveAll(path); rerr != nil {
				u.Log.Error("could not remove a request", "name", name, "error", rerr)
			}
		}
		if why != nil {
			consume()
			u.Log.Warn("ignored an entry of the requests directory", "name", name, "why", why)
			continue
		}
		err := u.handleRequest(ctx, data, consume)
		if ctx.Err() == nil {
			// A request that waits for the lock when the updater is stopped stays.
			consume()
		}
		if err != nil {
			u.Log.Error("a request failed", "name", name, "error", err)
			if first == nil {
				first = err
			}
		}
	}
	return first
}

// readRequest reads one entry: a regular file of the owner's, small.
func readRequest(path string, uid uint32) ([]byte, error) {
	if !strings.HasSuffix(path, ".json") {
		return nil, errors.New("its name does not end in .json")
	}
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0) //nolint:gosec // the server's file, checked below
	if err != nil {
		return nil, err
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return nil, err
	}
	st, ok := fi.Sys().(*syscall.Stat_t)
	switch {
	case !fi.Mode().IsRegular():
		return nil, errors.New("it is not a regular file")
	case !ok || st.Uid != uid:
		return nil, errors.New("it does not belong to the directory's owner")
	}
	b, err := io.ReadAll(io.LimitReader(f, maxRequestBytes+1))
	if err != nil {
		return nil, err
	}
	if len(b) > maxRequestBytes {
		return nil, fmt.Errorf("it is larger than %d bytes", maxRequestBytes)
	}
	return b, nil
}

// handleRequest acts on one request. consume removes its file: the engine's
// request is removed at once; the console's upgrade and rollback wait for
// the lock first, so a request that cannot run yet survives (a restart of
// the host included) and the path unit runs the updater again.
func (u *Updater) handleRequest(ctx context.Context, data []byte, consume func()) error {
	var k requestKind
	if err := json.Unmarshal(data, &k); err != nil {
		return fmt.Errorf("a request that is not JSON: %w", err)
	}
	switch k.Action {
	case EngineAction:
		consume()
		var req EngineRequest
		if err := json.Unmarshal(data, &req); err != nil {
			return err
		}
		return u.ReplaceEngineCredentials(ctx, req)
	case WatchdogAction:
		consume()
		return u.handleWatchdogConfig(data)
	case ActionUpgrade, ActionRollback, ActionCheck:
		return u.handleConsoleRequest(ctx, data, consume)
	}
	u.Log.Warn("a request the updater does not act on", "action", k.Action)
	return nil
}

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
// server still writing and are left. Only the replacement of the engine's
// credentials is acted on; an upgrade or rollback request the server may file
// is removed with a warning, since feature 4b of ADR-0052 is not built.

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
		if rerr := os.RemoveAll(path); rerr != nil {
			u.Log.Error("could not remove a request", "name", name, "error", rerr)
		}
		if why != nil {
			u.Log.Warn("ignored an entry of the requests directory", "name", name, "why", why)
			continue
		}
		if err := u.handleRequest(ctx, data); err != nil {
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

func (u *Updater) handleRequest(ctx context.Context, data []byte) error {
	var k requestKind
	if err := json.Unmarshal(data, &k); err != nil {
		return fmt.Errorf("a request that is not JSON: %w", err)
	}
	if k.Action != EngineAction {
		u.Log.Warn("a request the updater does not act on", "action", k.Action)
		return nil
	}
	var req EngineRequest
	if err := json.Unmarshal(data, &req); err != nil {
		return err
	}
	return u.ReplaceEngineCredentials(ctx, req)
}

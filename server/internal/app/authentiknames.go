package app

import (
	"context"
	"log/slog"
	"os"
	"path/filepath"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/namemoves"
)

// authentikNames writes the console's names where authentik-setup reads them
// (ADR-0061, slice 6): one file each, `primary` and, from step 1 until step 5,
// `old`. authentik-setup validates them and puts them in the context of
// EasyRMM's blueprint, which makes Authentik's redirect URIs, the enrollment
// flow's last redirect and the application's launch link. A name is written
// when the server starts and each time the moves change it.
type authentikNames struct {
	dir   string
	moves *namemoves.Service
	env   namemoves.Pair
	// confirm records a name as one the deployment's sign-in provider takes.
	confirm func(context.Context, string) error
	log     *slog.Logger
	last    [2]string
	wrote   bool
}

func newAuthentikNames(dir string, moves *namemoves.Service, env namemoves.Pair, confirm func(context.Context, string) error, log *slog.Logger) *authentikNames {
	return &authentikNames{dir: dir, moves: moves, env: env, confirm: confirm, log: log}
}

// want is the primary name and the old one ("" for none) in force now; ok is
// false when the moves cannot be read, so nothing changes.
func (n *authentikNames) want(ctx context.Context) (primary, old string, ok bool) {
	list, p, err := n.moves.Status(ctx, n.env)
	if err != nil || p.Console == "" {
		return "", "", false
	}
	return p.Console, namemoves.OpenFrom(list), true
}

// Sync writes the names if they differ from what it wrote last.
func (n *authentikNames) Sync(ctx context.Context) {
	primary, old, ok := n.want(ctx)
	if !ok || (n.wrote && n.last == [2]string{primary, old}) {
		return
	}
	if err := writeName(n.dir, "primary", primary); err != nil {
		n.log.Error("Authentik's names: writing the primary name failed", "error", err, "dir", n.dir)
		return
	}
	if err := writeName(n.dir, "old", old); err != nil {
		n.log.Error("Authentik's names: writing the old name failed", "error", err, "dir", n.dir)
		return
	}
	for _, o := range []string{primary, old} {
		if o == "" {
			continue
		}
		if err := n.confirm(ctx, o); err != nil {
			n.log.Warn("Authentik's names: recording the name for single sign-on failed", "error", err, "name", o)
		}
	}
	n.last, n.wrote = [2]string{primary, old}, true
	n.log.Info("Authentik's names written", "primary", primary, "old", old)
}

// Run follows the moves until ctx ends.
func (n *authentikNames) Run(ctx context.Context) {
	t := time.NewTicker(5 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			n.Sync(ctx)
		}
	}
}

// writeName puts value in dir/name, replacing the file whole (a reader sees the
// old or the new one, never half), and removes the file when value is "".
func writeName(dir, name, value string) error {
	path := filepath.Join(dir, name)
	if value == "" {
		if err := os.Remove(path); err != nil && !os.IsNotExist(err) {
			return err
		}
		return nil
	}
	f, err := os.CreateTemp(dir, "."+name+".*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	_, err = f.WriteString(value + "\n")
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err == nil {
		// Authentik's user reads it; nothing in it is secret.
		err = os.Chmod(tmp, 0o644) //nolint:gosec // Authentik's user reads it; nothing in it is secret
	}
	if err == nil {
		err = os.Rename(tmp, path)
	}
	if err != nil {
		_ = os.Remove(tmp)
	}
	return err
}

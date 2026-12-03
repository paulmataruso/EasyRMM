package app

import (
	"context"
	"log/slog"
	"net/url"
	"sync/atomic"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/config"
	"github.com/paulmataruso/easyrmm/server/internal/namemoves"
)

// meshFollower keeps everything that depends on MeshCentral's own name in step
// with the move's step 2 (ADR-0061, slice 5): MeshCentral's configuration, the
// address MeshAgents are told to use, the links to remote sessions and the name
// the certificate listener MeshCentral reads is for. The name is .env's until
// a super administrator takes step 2, then the move's, and .env's again when
// the move is moved back. A change is applied within a few seconds of the
// move's rows changing, on every server that shares the database.
type meshFollower struct {
	cfg   *config.Config
	d     *Deps
	moves *namemoves.Service
	log   *slog.Logger
	cur   atomic.Pointer[url.URL]
}

func newMeshFollower(cfg *config.Config, d *Deps, moves *namemoves.Service, log *slog.Logger) *meshFollower {
	f := &meshFollower{cfg: cfg, d: d, moves: moves, log: log}
	u := f.effective()
	if u == nil {
		u = cfg.MeshPublicURL
	}
	f.cur.Store(u)
	return f
}

// effective is the MeshCentral origin the moves say is in force, nil when
// they cannot be read (nothing changes then).
func (f *meshFollower) effective() *url.URL {
	if f.cfg.MeshPublicURL == nil {
		return nil
	}
	o, err := f.moves.MeshActiveNow()
	if err != nil {
		return nil
	}
	if u, err := url.Parse(o); err == nil && o != "" && u.Host != "" {
		return u
	}
	return f.cfg.MeshPublicURL
}

// url is the MeshCentral origin now.
func (f *meshFollower) url() *url.URL { return f.cur.Load() }

// host is MeshCentral's name now, "" without remote access.
func (f *meshFollower) host() string {
	if u := f.cur.Load(); u != nil {
		return u.Hostname()
	}
	return ""
}

// config is cfg with MeshCentral's name now: what the configuration written
// for MeshCentral is built from.
func (f *meshFollower) config() *config.Config {
	c := *f.cfg
	c.MeshPublicURL = f.cur.Load()
	return &c
}

// publish tells everything that follows MeshCentral's name.
func (f *meshFollower) publish(u *url.URL) {
	if f.d.Agents != nil && f.cfg.Mesh.Enabled {
		f.d.Agents.SetMeshServer(u)
	}
	if f.d.Remote != nil {
		f.d.Remote.SetMeshURL(u)
	}
}

// Run applies a change of MeshCentral's name until ctx ends. Its first
// reading is the one the server started with (newMeshFollower).
func (f *meshFollower) Run(ctx context.Context) {
	t := time.NewTicker(5 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		next := f.effective()
		cur := f.cur.Load()
		if next == nil || (cur != nil && next.Host == cur.Host) {
			continue
		}
		f.cur.Store(next)
		f.publish(next)
		if f.d.MeshSecrets != nil {
			if err := writeMeshConfig(f.config(), f.d.MeshSecrets, f.log); err != nil {
				f.log.Error("remote access: writing the MeshCentral configuration for its new name failed", "error", err)
				continue
			}
		}
		f.log.Info("MeshCentral's name changed", "name", next.Host)
	}
}

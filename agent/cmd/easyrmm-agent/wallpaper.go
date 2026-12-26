package main

import (
	"context"
	"path/filepath"

	"github.com/paulmataruso/easyrmm/agent/bginfo"
	"github.com/paulmataruso/easyrmm/agent/host"
)

// The session wallpaper (ADR-0111). Windows only, and only on a real
// installation: a test root has no console user.

// wallpaperManager is the manager for this machine, nil where there is none.
func (e *env) wallpaperManager() *bginfo.Manager {
	if !e.paths.Windows() || !e.paths.Real() {
		return nil
	}
	p := bginfo.NewPlatform(e.paths.Binary(), filepath.Join(e.paths.State(), "bginfo"))
	if p == nil {
		return nil
	}
	return &bginfo.Manager{
		P:         p,
		StatePath: filepath.Join(e.paths.State(), "bginfo-state.json"),
		Describe:  func() bginfo.Info { return bginfo.HostInfo(host.Facts(Version).OS) },
		Log:       e.log,
		Brokered:  brokeredRDP,
	}
}

// wallpaper starts the manager. It reconciles at once: a state file left by
// an agent that died is put right as soon as the server has answered.
func (e *env) wallpaper(ctx context.Context, server bginfo.Fetcher) *bginfo.Manager {
	m := e.wallpaperManager()
	if m != nil {
		// The organization's design (ADR-0142), kept beside the pictures.
		m.Designs = &bginfo.Designs{Fetch: server, Dir: m.P.Dir, Log: e.log, Ready: m.Wake}
		go m.Run(ctx)
	}
	return m
}

// wallpaperRestore puts the user's wallpaper back before the agent's files
// go (uninstall), whether or not a session is open.
func (e *env) wallpaperRestore() {
	if m := e.wallpaperManager(); m != nil {
		m.RestoreNow(context.Background())
	}
}

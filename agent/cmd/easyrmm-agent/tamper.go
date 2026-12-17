package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os/user"
	"time"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/agent/host"
	"github.com/paulmataruso/easyrmm/agent/tamper"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Tamper protection (ADR-0116), Windows only: nil platform elsewhere, so no
// policy is ever stored and nothing here gates anything.

// newTamperPlatform is the machine's enforcement; tests replace it.
var newTamperPlatform = tamper.NewPlatform

// tamperManager is the manager for this machine, nil where there is none.
func (e *env) tamperManager(c *client.Client) *tamper.Manager {
	if !e.paths.Windows() || !e.paths.Real() {
		return nil
	}
	p := newTamperPlatform()
	if p == nil {
		return nil
	}
	return &tamper.Manager{P: p, Dir: e.store.Dir(), Report: c.Tamper, Log: e.log}
}

// tamperReport tells the server of an attempt, best effort: a report that
// cannot be sent never changes what the command does.
func (e *env) tamperReport(ctx context.Context, kind, detail string) {
	cfg, key, err := e.store.Load()
	if err != nil || cfg.Server == "" || cfg.DeviceID == "" || key == nil {
		return
	}
	c, err := client.New(client.Options{Server: cfg.Server, CAFile: cfg.CAFile, TrustSystem: cfg.TrustSystem, Version: Version})
	if err != nil {
		return
	}
	c.SetIdentity(cfg.DeviceID, key)
	ctx, cancel := context.WithTimeout(ctx, client.UninstalledWait)
	defer cancel()
	actor := ""
	if u, err := user.Current(); err == nil {
		actor = u.Username
	}
	rep := agentproto.TamperReport{Kind: kind, At: time.Now().UTC().Format(time.RFC3339), Detail: detail, Actor: actor}
	if err := c.Tamper(ctx, rep); err != nil {
		e.log.Warn("the server did not hear of the uninstall attempt", "error", err)
	}
}

// tamperRelease unlocks the services for a removal that is allowed: the
// server's own, or one with the organization's code. It notes first that the
// removal is allowed, so that the running agent does not lock them again. An
// administrator's process cannot reset the lists of a locked service: it has
// SYSTEM do it through a one-shot task.
func (e *env) tamperRelease(ctx context.Context) error {
	dir := e.store.Dir()
	if tamper.Load(dir) == nil {
		return nil
	}
	if err := tamper.Authorize(dir, time.Now()); err != nil {
		return fmt.Errorf("noting that the removal is allowed: %w", err)
	}
	p := newTamperPlatform()
	if p == nil {
		return nil
	}
	err := p.Release(ctx)
	if err == nil || !e.paths.Real() {
		return err
	}
	exe, xerr := e.self()
	if xerr != nil {
		return err
	}
	if rerr := host.RunAsSystem(ctx, exe, "tamper-unlock"); rerr != nil {
		return fmt.Errorf("unlocking the services: %w (and as SYSTEM: %w)", err, rerr)
	}
	return nil
}

// tamperGate is the check of a removal the machine's user asked for. Only a
// removal the server instructed (uninstall --removal, whose instruction the
// agent verifies against the server's key) skips it. viaPackage is the MSI's
// own removal, which prepare-uninstall already cleared with the code.
func (e *env) tamperGate(ctx context.Context, code string, viaPackage bool) error {
	dir := e.store.Dir()
	p := tamper.Load(dir)
	if !p.Gated() {
		return nil
	}
	if viaPackage && tamper.ConsumeAuthorization(dir, time.Now()) {
		return nil
	}
	if err := p.Verify(code); err != nil {
		detail := "uninstall attempted with a wrong code"
		if errors.Is(err, tamper.ErrNoCode) {
			detail = "uninstall attempted without a code"
		}
		e.tamperReport(ctx, agentproto.TamperUninstallBlocked, detail)
		return fmt.Errorf("the agent was not uninstalled: %w", err)
	}
	return e.tamperRelease(ctx)
}

// prepareUninstall is what the MSI's removal runs first, as SYSTEM: with the
// organization's code it unlocks the services and says the removal that
// follows is allowed; without, it fails, and so does the removal.
func (e *env) prepareUninstall(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("prepare-uninstall", flag.ContinueOnError)
	code := fs.String("code", "", "the organization's uninstall code")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if supported() && !e.isRoot() && (e.paths.Root == "" || e.paths.Root == "/") {
		return e.needAdmin("uninstallation")
	}
	if err := e.openStore(); err != nil {
		return err
	}
	return e.tamperGate(ctx, *code, false)
}

// tamperUnlock is the one-shot task's command: it runs as SYSTEM and resets
// the services' access lists, but only for a removal that was allowed.
func (e *env) tamperUnlock(ctx context.Context) error {
	if err := e.openStore(); err != nil {
		return err
	}
	dir := e.store.Dir()
	if p := tamper.Load(dir); p.Gated() && !tamper.Authorized(dir, time.Now()) {
		return errors.New("no uninstall code was accepted; the services stay locked")
	}
	p := newTamperPlatform()
	if p == nil {
		return nil
	}
	return p.Release(ctx)
}

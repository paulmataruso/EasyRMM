package main

import (
	"context"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/agent/easypatch"
	"github.com/paulmataruso/easyrmm/agent/removal"
	"github.com/paulmataruso/easyrmm/agent/state"
	"github.com/paulmataruso/easyrmm/agent/trust"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Uninstalling on the server's instruction (ADR-0050).

// reportWaits are the pauses before each attempt to report a removal.
var reportWaits = []time.Duration{0, 5 * time.Second, 15 * time.Second, 30 * time.Second}

// removeEasyPatch takes the EasyPatch agent off the device; tests replace it. One agent installs both, so every removal of the
// EasyRMM agent (the console's, and the one the command line makes) removes both.
var removeEasyPatch = easypatch.Remove

// serviceInstalled reports whether the agent runs as an installed service,
// which an uninstall must leave before removing it.
func (e *env) serviceInstalled(ctx context.Context) bool {
	if !supported() || !e.hasServices() {
		return false
	}
	name := e.paths.AgentService().Name
	if e.paths.Windows() {
		return e.sd.State(ctx, name) != "not installed"
	}
	_, err := os.Stat(filepath.Join(e.paths.Units(), name))
	return err == nil
}

// launchRemoval starts the uninstaller outside the agent's service, or
// says that the agent, which has no service, uninstalls itself in its own
// process once it has stopped.
func (e *env) launchRemoval(ctx context.Context, file string) (bool, error) {
	if !e.serviceInstalled(ctx) {
		return true, nil
	}
	exe, err := os.Executable()
	if err != nil {
		return false, fmt.Errorf("finding the agent's executable: %w", err)
	}
	return false, e.startUninstaller(ctx, exe, file)
}

// removalFile is where the agent saves the instruction it acts on.
func (e *env) removalFile() string { return filepath.Join(e.store.Dir(), removal.File) }

// removeOnRequest uninstalls the agent on the server's instruction, saved
// at file: the service first, then MeshAgent, then a report to the server,
// then the agent's files. It runs outside the agent's service, or in the
// agent's own process when there is none.
func (e *env) removeOnRequest(ctx context.Context, file string) error {
	cfg, key, err := e.store.Load()
	if err != nil {
		return fmt.Errorf("reading the enrollment: %w", err)
	}
	b, err := os.ReadFile(file) //nolint:gosec // the agent's own state folder
	if err != nil {
		return fmt.Errorf("reading the uninstall instruction: %w", err)
	}
	var u agentproto.SignedUninstall
	if err := json.Unmarshal(b, &u); err != nil {
		return fmt.Errorf("reading the uninstall instruction: %w", err)
	}
	// Checked again: only an instruction the server signed removes the
	// agent this way, and only for the time it is valid.
	p, err := agentproto.VerifyUninstall(trust.HeldKeys(cfg), u, cfg.DeviceID, time.Now())
	if err != nil {
		return err
	}
	// The server's instruction is the authority: the services are unlocked
	// without the organization's code (ADR-0116).
	if err := e.tamperRelease(ctx); err != nil {
		e.log.Warn("unlocking the agent's services failed; removing anyway", "error", err)
	}
	c, err := client.New(client.Options{Server: cfg.Server, CAFile: cfg.CAFile, TrustSystem: cfg.TrustSystem, Version: Version})
	if err != nil {
		return err
	}
	c.SetIdentity(cfg.DeviceID, key)
	rep := agentproto.RemovedReport{ID: p.ID}
	name := e.paths.AgentService().Name
	// The recovery copy goes first (ADR-0069).
	if err := e.store.RemoveRecovery(); err != nil {
		e.log.Error("removing the recovery copy failed", "error", err)
	}
	if e.serviceInstalled(ctx) {
		if err := e.sd.Remove(ctx, name); err != nil {
			rep.Error = "Removing the agent's service failed: " + err.Error()
			e.reportRemoval(ctx, c, rep)
			// Back to work, so that the device can still be managed.
			if err := e.sd.Restart(ctx, name); err != nil {
				e.log.Error("starting the agent's service again failed", "error", err)
			}
			return errors.New(rep.Error)
		}
	}
	// The agent no longer runs: whatever else fails, it is removed.
	rep.Removed = true
	var left []string
	if err := e.mesh(cfg).Remove(ctx); err != nil {
		left = append(left, "MeshAgent was not removed: "+err.Error())
	}
	// Until rc.40 this path left the EasyPatch agent running (only the command line's removal took it).
	if err := removeEasyPatch(ctx, e.log); err != nil {
		e.log.Warn("the EasyPatch agent could not be removed", "error", err)
		left = append(left, "The EasyPatch agent was not removed: "+err.Error())
	}
	rep.Error = strings.Join(left, " ")
	e.reportRemoval(ctx, c, rep)
	later, err := e.removeFiles()
	if err != nil {
		e.log.Error("removing the agent's files failed", "error", err)
	}
	_, _ = fmt.Fprintln(e.stdout, "EasyRMM agent removed on the server's instruction.")
	if later {
		_, _ = fmt.Fprintf(e.stdout, "%s is in use; Windows deletes it at the next restart.\n", e.paths.Binary())
	}
	return err
}

// reportUninstalled tells the server that this agent is being uninstalled
// without its instruction, with how it was installed (ADR-0053, ADR-0056):
// best effort, within client.UninstalledWait, never a reason to fail the
// removal. It says whether the server heard; a server without the endpoint
// answers 404, which counts as not heard.
func (e *env) reportUninstalled(ctx context.Context, cfg *state.Config, key ed25519.PrivateKey) bool {
	if cfg.Server == "" || cfg.DeviceID == "" || key == nil {
		return false
	}
	c, err := client.New(client.Options{Server: cfg.Server, CAFile: cfg.CAFile, TrustSystem: cfg.TrustSystem, Version: Version})
	if err != nil {
		e.log.Warn("telling the server about the removal failed", "error", err)
		return false
	}
	c.SetIdentity(cfg.DeviceID, key)
	rep := agentproto.UninstalledReport{}
	if rec, err := e.store.LoadPackage(); err == nil && agentproto.ValidInstaller(rec.Kind) {
		rep.Installer = rec.Kind
	}
	if err := c.Uninstalled(ctx, rep); err != nil {
		e.log.Warn("the server did not hear of the removal", "error", err)
		return false
	}
	return true
}

// reportRemoval tells the server how the removal went, trying a few times:
// a device that is being deleted has no other way to say so. A server that
// no longer knows the device has deleted it already.
func (e *env) reportRemoval(ctx context.Context, c *client.Client, rep agentproto.RemovedReport) {
	for i, wait := range reportWaits {
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
		err := c.Removed(ctx, rep)
		if err == nil || client.Code(err) == "device_unknown" {
			return
		}
		e.log.Warn("reporting the removal to the server failed", "error", err, "attempt", i+1)
	}
}

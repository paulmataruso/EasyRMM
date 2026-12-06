package main

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"time"

	"github.com/paulmataruso/easyrmm/agent/host"
	"github.com/paulmataruso/easyrmm/agent/logcollect"
	"github.com/paulmataruso/easyrmm/agent/logconfig"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// The Windows collector (ADR-0060, slice 3) is a service of its own,
// easyrmm-collect, which runs this program as `collect` under the virtual
// account NT SERVICE\easyrmm-collect. The agent installs, configures, starts,
// updates and removes it from logs.collect, once a minute like the Linux
// unit; the uploader and the collector meet in the spool.

// collectorResync is how often a running service's configuration and the
// logs' access lists are put right again.
const collectorResync = time.Hour

// windowsCollector is the supervisor's memory of the service.
type windowsCollector struct {
	// synced: the service was made right since this agent started, and
	// restarted if it was running, so that it runs this agent's build.
	synced   bool
	syncedAt time.Time
	// lastErr is the last failure said, so that a minute's retry is not
	// repeated in the log.
	lastErr string
	// protect and run are the Windows folder and program calls, replaced by
	// tests; nil is the real one.
	protect func(dir, sid string) error
	// program sets who may run the agent's program: nil is host.ProtectProgram.
	program func(dir string, readers ...string) error
	run     logconfig.Runner
}

func (w *windowsCollector) logconfig(e *env) *logconfig.Windows {
	return &logconfig.Windows{Store: logconfig.NewStore(e.paths.State()), Run: w.run}
}

// state is the service's state in the manager's words.
func (w *windowsCollector) state(ctx context.Context, e *env) string {
	return e.sd.State(ctx, host.CollectorWindowsService)
}

func serviceRunning(state string) bool { return state == "running" || state == "starting" }

// ensure makes the service, its spool and its read access exist and run.
// It looks at the service every minute and puts everything right when the
// service is not running, when the agent has just started (the agent may be
// a new build, which the service must run too) and every hour.
func (w *windowsCollector) ensure(ctx context.Context, e *env, configuring bool, dir string) {
	state := w.state(ctx, e)
	running := serviceRunning(state)
	if running && w.synced && time.Since(w.syncedAt) < collectorResync {
		return
	}
	err := w.install(ctx, e, configuring, dir, running && !w.synced)
	if err != nil {
		if msg := err.Error(); msg != w.lastErr {
			e.log.Warn("the log collector could not be started", "error", err)
			w.lastErr = msg
		}
		return
	}
	if !w.synced || w.lastErr != "" {
		e.log.Info("the log collector service is installed and running", "service", host.CollectorWindowsService)
	}
	w.synced, w.syncedAt, w.lastErr = true, time.Now(), ""
}

func (w *windowsCollector) install(ctx context.Context, e *env, configuring bool, dir string, restart bool) error {
	protect := w.protect
	if protect == nil {
		protect = host.ProtectSpool
	}
	if err := protect(dir, logconfig.CollectorSID()); err != nil {
		return fmt.Errorf("making the collector's spool: %w", err)
	}
	// The service account runs the agent's program, which the program
	// folder's list shuts to everyone else.
	if err := w.programAccess(e, logconfig.CollectorSID()); err != nil {
		return fmt.Errorf("letting the collector run the agent's program: %w", err)
	}
	// Configure logging gives the collector its read access where it is on;
	// where it is off, the agent does (ADR-0060, Reading, without any group).
	if !configuring {
		e.recordMu.Lock()
		rep := w.logconfig(e).GrantCollector(ctx)
		e.recordMu.Unlock()
		e.reportCollectorAccess(rep)
	}
	svc := e.paths.CollectorService(dir)
	if err := e.sd.Install(ctx, svc); err != nil {
		return err
	}
	if restart {
		return e.sd.Restart(ctx, svc.Name)
	}
	return nil
}

// programAccess sets the program folder's list: the agent's own entries and
// each reader's read and execute.
func (w *windowsCollector) programAccess(e *env, readers ...string) error {
	f := w.program
	if f == nil {
		f = host.ProtectProgram
	}
	return f(filepath.Dir(e.paths.Binary()), readers...)
}

// programReaders are the accounts the program folder's list must let run the
// agent's program: the collector's, while its service is installed. Protecting
// the folder without it would shut the service out again.
func (e *env) programReaders(ctx context.Context) []string {
	if !e.paths.Windows() || e.sd.State(ctx, host.CollectorWindowsService) == "not installed" {
		return nil
	}
	return []string{logconfig.CollectorSID()}
}

// off removes the service of a collector switched off, once.
func (w *windowsCollector) off(ctx context.Context, e *env, dir string) {
	if st := w.state(ctx, e); st == "not installed" || st == "unknown" {
		return
	}
	w.remove(ctx, e, dir)
	*w = windowsCollector{protect: w.protect, program: w.program, run: w.run}
}

// removeWindowsCollector stops and deletes the service, puts back the access
// lists the agent changed for it and deletes its spool. A computer without
// the service is left as it is.
func (e *env) removeWindowsCollector(ctx context.Context) {
	(&windowsCollector{}).remove(ctx, e, e.collectDir())
}

// collectDir is the collector's spool: beside the agent's state folder.
func (e *env) collectDir() string {
	if e.paths.Real() {
		return collectSpool()
	}
	return filepath.Join(filepath.Dir(e.paths.State()), "Collect")
}

func (w *windowsCollector) remove(ctx context.Context, e *env, dir string) {
	if !e.paths.Windows() {
		return
	}
	if err := e.sd.Remove(ctx, host.CollectorWindowsService); err != nil {
		e.log.Warn("the log collector service could not be removed", "error", err)
		return
	}
	e.recordMu.Lock()
	rep := w.logconfig(e).UndoCollector(ctx)
	e.recordMu.Unlock()
	e.reportCollectorAccess(rep)
	// Take the program access back, if the program folder is still there.
	if _, err := os.Stat(filepath.Dir(e.paths.Binary())); err == nil {
		if err := w.programAccess(e); err != nil {
			e.log.Warn("the collector's access to the agent's program could not be taken back", "error", err)
		}
	}
	if err := os.RemoveAll(dir); err != nil {
		e.log.Warn("the collector's spool could not be deleted", "error", err)
	}
}

// reportCollectorAccess writes what a grant or its undo left undone to the
// agent's log: a log the collector cannot read is the reason it collects
// nothing from it.
func (e *env) reportCollectorAccess(rep logconfig.Report) {
	for _, i := range rep.Items {
		switch i.Status {
		case logconfig.StatusFailed:
			e.log.Warn("the log collector's read access failed", "log", i.ID, "detail", i.Detail)
		case logconfig.StatusManaged, logconfig.StatusCheck, logconfig.StatusLeft:
			e.log.Info("the log collector's read access was left", "log", i.ID, "status", i.Status, "detail", i.Detail)
		case logconfig.StatusSet, logconfig.StatusRemoved:
			e.log.Info("the log collector's read access", "log", i.ID, "status", i.Status)
		}
	}
}

// serviceReader names the collector service in the status the agent sends:
// a Failures of 1 says the service is not running.
const serviceReader = "service:" + host.CollectorWindowsService

// withServiceHealth adds the service's health to the collector's account: a
// collector service that is not running is a stretch nothing is read, which
// the server shows like any reader that fails. expect is false where there is
// no Windows service to look at.
func withServiceHealth(cs *logcollect.Status, expect bool, state string) *logcollect.Status {
	if !expect || serviceRunning(state) {
		return cs
	}
	out := *cs
	out.Readers = append(append([]agentproto.ReaderStatus(nil), cs.Readers...), agentproto.ReaderStatus{Reader: serviceReader, Failures: 1})
	return &out
}

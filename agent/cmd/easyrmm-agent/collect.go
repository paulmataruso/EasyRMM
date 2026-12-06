package main

import (
	"context"
	"errors"
	"flag"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/agent/host"
	"github.com/paulmataruso/easyrmm/agent/logcollect"
	"github.com/paulmataruso/easyrmm/agent/settings"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// auditDir is where auditd writes its log.
const auditDir = "/var/log/audit"

// collect is the log collector's process (ADR-0060): it reads, redacts and
// writes blocks to its spool and sends nothing. It never opens the agent's
// state, key or configuration, which its unit or service keeps out of reach.
func (e *env) collect(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("collect", flag.ContinueOnError)
	spool := fs.String("spool", "", "the directory blocks are written to")
	audit := fs.String("audit-socket", "", "the agent's socket that passes auditd's log (Linux)")
	auth := fs.String("auth-socket", "", "the agent's socket that passes the authentication log's files (Linux)")
	every := fs.Duration("every", 30*time.Second, "how often the sources are read")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if fs.NArg() != 0 {
		return errors.New("collect takes no arguments")
	}
	log := slog.New(slog.NewTextHandler(e.stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))
	return logcollect.Run(ctx, logcollect.Options{Spool: *spool, AuditSocket: *audit, AuthSocket: *auth, Every: *every, Log: log})
}

// collectUnit writes and starts, or stops and removes, the collector's unit.
func (e *env) collectUnit(args []string) error {
	if len(args) != 1 || (args[0] != "install" && args[0] != "remove") {
		return errors.New("usage: easyrmm-agent collect-unit install|remove")
	}
	if runtime.GOOS != "linux" {
		return errors.New("the collector's unit is a systemd unit; on Windows the collector is a service of its own")
	}
	if !e.isRoot() {
		return errors.New("run as root")
	}
	if args[0] == "remove" {
		return logcollect.RemoveUnit(logcollect.UnitPath)
	}
	self, err := e.self()
	if err != nil {
		return err
	}
	return logcollect.InstallUnit(logcollect.UnitPath, self, host.AgentUnit)
}

// collectSpool is the collector's spool on this computer.
func collectSpool() string {
	if runtime.GOOS == "windows" {
		pd := os.Getenv("ProgramData")
		if pd == "" {
			pd = `C:\ProgramData`
		}
		return filepath.Join(pd, "EasyRMM", "Collect")
	}
	return logcollect.SpoolDir
}

// startCollected uploads the collector's blocks and, on Linux, passes it
// auditd's log. It starts nothing unless the collector's spool exists, which
// only an installed collector makes: a computer without one is untouched.
func (e *env) startCollected(ctx context.Context, g *sync.WaitGroup, c *client.Client, sa *settings.Agent) {
	g.Go(func() { e.superviseCollection(ctx, c, sa) })
}

// collectStep is what the supervisor does next about the collector.
type collectStep int

const (
	stepNothing collectStep = iota
	stepStart               // the collector's unit is installed and the uploader runs
	stepStop                // the collector is removed and its spool deleted
)

// collectPlan decides from the switch (on, and held at all), whether the
// collector's spool exists and whether the uploader runs. A computer with a
// collector installed by hand and no setting from the server goes on as it
// did; a setting turned off removes the collector and deletes what it had not
// sent (ADR-0060, Two switches).
func collectPlan(on, held, canInstall, spool, running bool) collectStep {
	switch {
	case held && !on:
		if spool || running {
			return stepStop
		}
	case held && on:
		if canInstall && !spool {
			return stepStart
		}
		if spool && !running {
			return stepStart
		}
	case spool && !running:
		return stepStart
	}
	return stepNothing
}

// superviseCollection starts and stops the collector and the uploader as the
// platform's switch (logs.collect) says, once a minute.
func (e *env) superviseCollection(ctx context.Context, c *client.Client, sa *settings.Agent) {
	dir := collectSpool()
	var stop func()
	var done sync.WaitGroup
	defer func() {
		if stop != nil {
			stop()
		}
		done.Wait()
	}()
	linux := runtime.GOOS == "linux" && e.isRoot()
	for {
		on, held := sa.Switch(settings.LogsCollectKey)
		fi, err := os.Stat(dir)
		spool := err == nil && fi.IsDir()
		switch collectPlan(on, held, linux, spool, stop != nil) {
		case stepStart:
			if linux && !spool {
				self, err := e.self()
				if err == nil {
					err = logcollect.InstallUnit(logcollect.UnitPath, self, host.AgentUnit)
				}
				if err != nil {
					e.log.Warn("the log collector could not be started", "error", err)
					break
				}
				e.log.Info("the log collector is installed and started")
				// The unit makes its spool as it starts.
				for range 20 {
					if fi, err := os.Stat(dir); err == nil && fi.IsDir() {
						break
					}
					select {
					case <-ctx.Done():
						return
					case <-time.After(time.Second):
					}
				}
			}
			if stop == nil {
				cctx, cancel := context.WithCancel(ctx)
				stop = cancel
				u := &logcollect.Uploader{Spool: &logcollect.Spool{Dir: dir}, Send: sendCollected(c), Log: e.log}
				done.Go(func() { u.Run(cctx) })
				if linux {
					done.Go(func() {
						sock := filepath.Join(dir, logcollect.AuditSocketName)
						err := logcollect.ServeAudit(cctx, sock, func() ([]*os.File, error) { return logcollect.AuditFiles(auditDir) })
						if err != nil && cctx.Err() == nil {
							e.log.Warn("the audit log is not passed to the collector", "error", err)
						}
					})
					done.Go(func() {
						sock := filepath.Join(dir, logcollect.AuthSocketName)
						err := logcollect.ServeAudit(cctx, sock, func() ([]*os.File, error) { return logcollect.AuthFiles(logcollect.JournalKeepsNothing()) })
						if err != nil && cctx.Err() == nil {
							e.log.Warn("the authentication log's files are not passed to the collector", "error", err)
						}
					})
				}
			}
		case stepStop:
			if stop != nil {
				stop()
				stop = nil
				done.Wait()
			}
			if linux {
				_ = os.RemoveAll("/var/lib/private/" + logcollect.StateDirName)
				if err := logcollect.RemoveUnit(logcollect.UnitPath); err != nil {
					e.log.Warn("the log collector could not be removed", "error", err)
				}
			}
			if err := os.RemoveAll(dir); err != nil {
				e.log.Warn("the collector's spool could not be deleted", "error", err)
			} else {
				e.log.Info("log collection is off: the collector is removed and what it held is deleted")
			}
		}
		e.writeSources(dir, sa)
		e.logStatus.setCollection(collectionStatus(runtime.GOOS, held, on, stop != nil))
		if cs, ok := logcollect.ReadStatus(dir); ok && stop != nil {
			e.logStatus.setCollector(&cs)
		} else {
			e.logStatus.setCollector(nil)
		}
		if linux && stop != nil {
			e.logStatus.setFile(fileSourceStatus(logcollect.JournalKeepsNothing(), logcollect.HaveAuthFile))
		} else {
			e.logStatus.setFile(nil)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(time.Minute):
		}
	}
}

// writeSources hands the organization's source settings (logs.sources) to the
// collector through its spool, which it reads before every pass. It writes
// nothing while the spool does not exist.
func (e *env) writeSources(dir string, sa *settings.Agent) {
	if fi, err := os.Stat(dir); err != nil || !fi.IsDir() {
		return
	}
	raw, _ := sa.Raw(settings.LogsSourcesKey)
	if _, err := logcollect.WritePolicy(dir, raw); err != nil {
		e.log.Warn("the log source settings could not be handed to the collector", "error", err)
	}
}

// sendCollected sends a batch through the client; a server without the
// endpoint, or whose log store is down, is one the blocks wait for.
func sendCollected(c *client.Client) logcollect.SendFunc {
	return func(ctx context.Context, b agentproto.CollectedBatch) (agentproto.CollectedAck, error) {
		ack, err := c.CollectedLogs(ctx, b)
		var ce *client.Error
		if errors.As(err, &ce) && (ce.Status == http.StatusNotFound || ce.Status == http.StatusServiceUnavailable) {
			return ack, logcollect.ErrUnsupported
		}
		return ack, err
	}
}

// sendChanges sends the audit changes Configure logging made, in a request of
// the collected logs' route with no blocks. A server that takes no collected
// logs is one they are dropped for: it would not know what to do with them.
func sendChanges(c *client.Client) changeSender {
	return func(ctx context.Context, changes []agentproto.CollectedChange) error {
		_, err := c.CollectedLogs(ctx, agentproto.CollectedBatch{Changes: changes})
		var ce *client.Error
		if errors.As(err, &ce) && ce.Status == http.StatusNotFound {
			return nil
		}
		return err
	}
}

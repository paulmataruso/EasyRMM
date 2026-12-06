package main

import (
	"context"
	"os/user"
	"runtime"
	"strconv"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/agent/logconfig"
	"github.com/paulmataruso/easyrmm/agent/settings"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// jobsUser is the user EasyRMM's Linux jobs run as (ADR-0060), when there is one.
const jobsUser = "easyrmm-jobs"

// loggingEvery is how often Configure logging looks at its switch, and
// loggingReapply the longest it goes without checking its settings still hold
// (Group Policy and others change them).
const (
	loggingEvery   = time.Minute
	loggingReapply = time.Hour
)

// logConfigurer is Configure logging for this computer.
type logConfigurer interface {
	Apply(context.Context) logconfig.Report
	Undo(context.Context) logconfig.Report
}

// newLogConfigurer is the one for this operating system, with set read now.
func (e *env) newLogConfigurer(set logconfig.Settings) logConfigurer {
	store := logconfig.NewStore(e.paths.State())
	if runtime.GOOS == "windows" {
		return &logconfig.Windows{Store: store, Settings: set, Owners: logconfig.PowerShellOwnerReader(logconfig.SystemRunner, windowsPowerShell())}
	}
	return &logconfig.Linux{Store: store, JobsUID: jobsUID}
}

// jobsUID is the jobs' user's ID, if the computer has one.
func jobsUID() (int, bool) {
	u, err := user.Lookup(jobsUser)
	if err != nil {
		return 0, false
	}
	n, err := strconv.Atoi(u.Uid)
	return n, err == nil
}

// loggingSettings reads the switches that go with Configure logging.
func loggingSettings(sa *settings.Agent) logconfig.Settings {
	cmd, held := sa.Switch(settings.LogsCommandLinesKey)
	dc, _ := sa.Switch(settings.LogsDomainControllersKey)
	return logconfig.Settings{CommandLines: cmd || !held, DomainControllers: dc}
}

// startLogging applies Configure logging when its switch is on and the agent
// is allowed to change the computer, and puts back what it changed when the
// switch is turned off. Nothing is configured while the server holds no value.
func (e *env) startLogging(ctx context.Context, g *sync.WaitGroup, sa *settings.Agent, send changeSender) {
	if !supported() || (!e.isRoot() && !e.paths.Windows()) {
		return
	}
	g.Go(func() { e.superviseLogging(ctx, sa, send) })
}

// changeSender tells the server the audit changes Configure logging made, so
// that the events they cause are not alerted as someone else's (ADR-0060). It
// may be nil.
type changeSender func(ctx context.Context, changes []agentproto.CollectedChange) error

func (e *env) superviseLogging(ctx context.Context, sa *settings.Agent, send changeSender) {
	var lastSig string
	var last time.Time
	var pending []agentproto.CollectedChange
	for {
		on, held := sa.Switch(settings.LogsConfigureKey)
		set := loggingSettings(sa)
		sig := strconv.FormatBool(on) + strconv.FormatBool(held) + strconv.FormatBool(set.CommandLines) + strconv.FormatBool(set.DomainControllers)
		due := sig != lastSig || time.Since(last) >= loggingReapply
		if due && held {
			lc := e.newLogConfigurer(set)
			began := time.Now()
			var rep logconfig.Report
			e.recordMu.Lock()
			if on {
				rep = lc.Apply(ctx)
			} else {
				rep = lc.Undo(ctx)
			}
			e.recordMu.Unlock()
			e.reportLogging(on, rep)
			lastSig, last = sig, time.Now()
			pending = append(pending, rep.AuditChanges(runtime.GOOS == "windows", began, last)...)
			if len(pending) > agentproto.MaxCollectedChanges {
				pending = pending[len(pending)-agentproto.MaxCollectedChanges:]
			}
		}
		if len(pending) > 0 && send != nil {
			// A server that cannot take them now gets them next time.
			if err := send(ctx, pending); err == nil {
				pending = nil
			} else if ctx.Err() == nil {
				e.log.Debug("the audit changes could not be sent yet", "error", err)
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(loggingEvery):
		}
	}
}

// reportLogging writes what a run did to the agent's log, which the console
// shows on the device. A setting left as it was is not repeated each hour.
func (e *env) reportLogging(on bool, rep logconfig.Report) {
	verb := "configured"
	if !on {
		verb = "undone"
	}
	changed := 0
	for _, i := range rep.Items {
		switch i.Status {
		case logconfig.StatusFailed:
			e.log.Warn("logging "+verb+": a setting failed", "setting", i.ID, "detail", i.Detail)
		case logconfig.StatusInPlace, logconfig.StatusSkipped:
		case logconfig.StatusManaged, logconfig.StatusCheck, logconfig.StatusLeft:
			e.log.Info("logging: a setting was left", "setting", i.ID, "status", i.Status, "detail", i.Detail)
		default:
			changed++
			e.log.Info("logging: "+i.Status, "setting", i.ID, "detail", i.Detail)
		}
	}
	e.logStatus.setConfigure(on, rep, time.Now())
	e.log.Info("Configure logging finished", "mode", verb, "changes", changed)
}

// loggingUndo puts back what Configure logging changed, before the agent's
// state goes with an uninstall. It never fails the uninstall.
func (e *env) loggingUndo() {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Minute)
	defer cancel()
	store := logconfig.NewStore(e.paths.State())
	if len(store.Load().Changes) == 0 {
		return
	}
	lc := e.newLogConfigurer(logconfig.Settings{})
	e.recordMu.Lock()
	rep := lc.Undo(ctx)
	if w, ok := lc.(*logconfig.Windows); ok {
		rep.Items = append(rep.Items, w.UndoCollector(ctx).Items...)
	}
	e.recordMu.Unlock()
	e.reportLogging(false, rep)
}

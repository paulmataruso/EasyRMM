package main

import (
	"context"
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"time"

	"github.com/paulmataruso/easyrmm/agent/host"
	"github.com/paulmataruso/easyrmm/agent/jobs"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Restarting the agent on the console's request (native action agent.restart).
// The agent asks the service manager to restart it a few seconds from now,
// from outside the agent's own process (host.RestartScheduler), answers the
// job, and goes on until it is stopped. The new process finds the marker the
// request left and says in the agent's log that it is up again.

// restartMarker is the file in the state folder that tells the next start
// that a restart was asked for.
const restartMarker = "restart-requested.json"

// restartMarkerLife is how long a marker counts: a start long after the
// request has nothing to do with it.
const restartMarkerLife = 15 * time.Minute

// restartRequest is the marker's content.
type restartRequest struct {
	At time.Time `json:"at"`
}

// restartAgent is the native handler of agent.restart. updating says whether
// the agent is updating, in which case it refuses; it may be nil.
func (e *env) restartAgent(updating func() bool) jobs.NativeHandler {
	fail := func(code, msg string) string {
		return agentproto.NativeResult(agentproto.NativeAgentRestartVersion, nil, code, msg)
	}
	return func(ctx context.Context, _ []byte) string {
		if updating != nil && updating() {
			return fail(agentproto.ReasonAgentUpdating, "The agent is updating. Restart it when the update has finished.")
		}
		rs, ok := e.sd.(host.RestartScheduler)
		if !ok || !supported() || !e.hasServices() || !e.serviceInstalled(ctx) {
			return fail("no_service", "This agent does not run as a service, so it cannot restart itself.")
		}
		marker := filepath.Join(e.store.Dir(), restartMarker)
		at := e.now()
		b, err := json.Marshal(restartRequest{At: at.UTC()})
		if err == nil {
			err = os.WriteFile(marker, b, 0o600)
		}
		if err != nil {
			return fail("marker", "The agent could not note the restart: "+err.Error())
		}
		if err := rs.ScheduleRestart(ctx, e.paths.AgentService()); err != nil {
			_ = os.Remove(marker)
			return fail("schedule_failed", "The computer's service manager did not take the restart: "+err.Error())
		}
		e.log.Info("a restart of the agent is scheduled", "in", host.RestartDelay.String())
		return agentproto.NativeResult(agentproto.NativeAgentRestartVersion,
			map[string]any{"scheduled": true, "afterSeconds": int(host.RestartDelay / time.Second)}, "", "")
	}
}

// reportRestarted tells the log, once, that a restart that was asked for has
// happened: the agent is running again. The marker is removed whatever it says.
func (e *env) reportRestarted() {
	marker := filepath.Join(e.store.Dir(), restartMarker)
	b, err := os.ReadFile(marker) //nolint:gosec // the agent's own state folder
	if errors.Is(err, fs.ErrNotExist) {
		return
	}
	_ = os.Remove(marker)
	var r restartRequest
	if err != nil || json.Unmarshal(b, &r) != nil || r.At.IsZero() {
		return
	}
	if since := e.now().Sub(r.At); since >= 0 && since < restartMarkerLife {
		e.log.Info("the agent restarted as the console asked and is running again", "asked_at", r.At.Format(time.RFC3339), "seconds", int(since.Seconds()))
	}
}

package app

import (
	"context"
	"encoding/json"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/agentinstall"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
)

// hypervInstallJobs starts the agent install's host actions and reads their results (ADR-0104). The caller is the operator for what a
// person asked for (so the action's permission, step-up and audit are theirs) and the system for the watcher's reads of the progress.
type hypervInstallJobs struct{ jobs *jobs.Service }

func (j hypervInstallJobs) Run(ctx context.Context, c access.Caller, device uuid.UUID, action string, params json.RawMessage, confirm string) (uuid.UUID, error) {
	run, err := j.jobs.RunWinmod(ctx, c, jobs.WinmodInput{DeviceID: device, Action: action, Params: params, Confirm: confirm, Automatic: c.IsSystem()})
	if err != nil {
		return uuid.Nil, err
	}
	return run.RunID, nil
}

func (j hypervInstallJobs) Result(ctx context.Context, c access.Caller, run uuid.UUID) (agentinstall.RunResult, error) {
	r, err := j.jobs.ReadWinmodResult(ctx, c, run)
	if err != nil {
		return agentinstall.RunResult{}, err
	}
	out := agentinstall.RunResult{Device: r.DeviceID, Action: r.Action, FinishedAt: r.FinishedAt, Data: r.Data}
	if r.OK != nil {
		out.Done, out.OK = true, *r.OK
	}
	var f struct {
		Code string `json:"code"`
	}
	if len(r.Failure) > 0 && json.Unmarshal(r.Failure, &f) == nil {
		out.Code = f.Code
	}
	return out, nil
}

// hypervInstallEvent is the install's view of a recorded result of a Hyper-V module action.
func hypervInstallEvent(ev jobs.WinmodResultEvent) agentinstall.ResultEvent {
	out := agentinstall.ResultEvent{Action: ev.Action.Name, Device: ev.DeviceID, Params: ev.Params}
	if ev.Result != nil {
		out.OK, out.Data = ev.Result.OK, ev.Result.Data
		if !ev.Result.OK && ev.Result.Error != nil {
			out.ErrCode = ev.Result.Error.Code
		}
	}
	return out
}

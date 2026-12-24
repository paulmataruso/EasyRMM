package app

import (
	"context"
	"encoding/json"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentapi"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/agentinstall"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/trmmimport"
)

// winmodRunner is the part of the jobs service the install uses (jobs.Service has it).
type winmodRunner interface {
	RunWinmod(ctx context.Context, c access.Caller, in jobs.WinmodInput) (*jobs.WinmodRun, error)
	ReadWinmodResult(ctx context.Context, c access.Caller, run uuid.UUID) (*jobs.WinmodResult, error)
}

// hypervInstallJobs starts the agent install's host actions and reads their results (ADR-0104). The caller is the operator for what a
// person asked for (so the action's permission, step-up and audit are theirs) and the system for the watcher's reads of the progress.
type hypervInstallJobs struct{ jobs winmodRunner }

// hypervInstallAddresses are the server addresses a guest may install from: the console's own, the first being the default. A request never
// names its own.
func hypervInstallAddresses(list []agentapi.Address) func() []agentinstall.Address {
	return func() []agentinstall.Address {
		out := make([]agentinstall.Address, 0, len(list))
		for _, a := range list {
			out = append(out, agentinstall.Address{URL: a.URL, KeyPin: a.KeyPin, CurlPin: a.Pin})
		}
		return out
	}
}

// trmmImportAddresses are the server's addresses for computers moved from TacticalRMM (ADR-0123), with each address's pins.
func trmmImportAddresses(list []agentapi.Address) func() []trmmimport.Address {
	return func() []trmmimport.Address {
		out := make([]trmmimport.Address, 0, len(list))
		for _, a := range list {
			out = append(out, trmmimport.Address{URL: a.URL, KeyPin: a.KeyPin, CurlPin: a.Pin})
		}
		return out
	}
}

// hypervInstallReach are the other origins the agents a VM install puts in will use: the patching engine's public address (the EasyPatch
// agent downloads and enrolls there) and MeshCentral's (read when asked, since a name move changes it). The check tries each from the guest.
func hypervInstallReach(d *Deps) func(ctx context.Context) []string {
	return func(ctx context.Context) []string {
		var out []string
		if d.EasyPatch != nil {
			if c, err := d.EasyPatch.Connection(ctx); err == nil && c.PublicURL != "" {
				out = append(out, c.PublicURL)
			}
		}
		if d.meshFollow != nil {
			if u := d.meshFollow.url(); u != nil {
				out = append(out, u.Scheme+"://"+u.Host)
			}
		}
		return out
	}
}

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
	out := agentinstall.ResultEvent{Action: ev.Action.Name, Device: ev.DeviceID, Org: ev.OrgID, Site: ev.SiteID, Params: ev.Params}
	if ev.Result != nil {
		out.OK, out.Data = ev.Result.OK, ev.Result.Data
		if !ev.Result.OK && ev.Result.Error != nil {
			out.ErrCode = ev.Result.Error.Code
		}
	}
	return out
}

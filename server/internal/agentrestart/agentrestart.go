// Package agentrestart restarts the EasyRMM agent of a Windows or Linux
// computer from the console. The agent schedules its own restart through the
// computer's service manager, in a way that survives its exit, and says in its
// log once it is up again. The action is tier 2 (ADR-0077): it needs the
// computer's name typed, and it is recorded in the audit log. It is a native
// job of the kind agent_restart (package jobs).
package agentrestart

import (
	"context"
	"encoding/json"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// AuditAction is the record each restart writes.
const AuditAction = "device.agent_restart"

// timeout is how long the job may run: the agent answers when the restart is
// scheduled, within seconds.
const timeout = 120

// Service starts restarts.
type Service struct {
	devices *devices.Service
	jobs    *jobs.Service
}

// New returns a Service and registers it to read the results of agent_restart
// jobs: a result that says no fails the run, with the agent's reason.
func New(ds *devices.Service, js *jobs.Service) *Service {
	s := &Service{devices: ds, jobs: js}
	js.RegisterNative(jobs.KindAgentRestart, func(_ context.Context, _ pgx.Tx, r jobs.NativeResult) error {
		if msg, failed := nativeFailure(r.Stdout); failed {
			return jobs.RefusedResult("the agent did not restart: " + strings.TrimSuffix(msg, "."))
		}
		return nil
	})
	return s
}

// nativeFailure reads the last line of the agent's output: whether it is a
// result that says no, and the reason it gives.
func nativeFailure(stdout string) (string, bool) {
	lines := strings.Split(strings.TrimSpace(stdout), "\n")
	last := strings.TrimSpace(lines[len(lines)-1])
	body, ok := strings.CutPrefix(last, agentproto.NativeResultPrefix)
	if !ok {
		return "", false
	}
	var env struct {
		OK    bool `json:"ok"`
		Error struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if json.Unmarshal([]byte(body), &env) != nil || env.OK {
		return "", false
	}
	if env.Error.Message == "" {
		return "no reason was given", true
	}
	return env.Error.Message, true
}

// Start restarts the agent of a device. confirm is the computer's name, typed
// (tier 2). It needs device.edit at the computer's site.
func (s *Service) Start(ctx context.Context, c access.Caller, deviceID uuid.UUID, confirm string) (*jobs.Job, error) {
	d, err := s.devices.Get(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	if d.Platform != "linux" && d.Platform != "windows" {
		return nil, apperr.Invalid("deviceId", "The agent can restart itself on Linux and Windows computers; this is not one.")
	}
	if !c.Can(rbac.PermDeviceEdit, rbac.Site(d.OrganizationID, d.SiteID)) {
		return nil, apperr.Forbidden()
	}
	if d.Agent == nil {
		return nil, apperr.Invalid("deviceId", "This computer has no EasyRMM agent.")
	}
	if !strings.EqualFold(strings.TrimSpace(confirm), strings.TrimSpace(d.Name)) {
		return nil, apperr.Invalid("confirm", "The name typed is not the computer's name.")
	}
	if u := d.Agent.Update; u != nil && u.Status == devices.UpdateUpdating {
		return nil, apperr.Conflict("agent_updating", "The agent is updating. Restart it when the update has finished.")
	}
	payload, err := json.Marshal(map[string]string{"action": "restart"})
	if err != nil {
		return nil, err
	}
	return s.jobs.CreateNativeJob(ctx, c, deviceID, jobs.NativeJob{
		Kind: jobs.KindAgentRestart, Name: "Restart the agent on " + d.Name, Shell: agentproto.ShellNative, Body: agentproto.NativeAgentRestart,
		Args: []string{}, Params: json.RawMessage(`{}`), Timeout: timeout, Payload: payload, Perm: rbac.PermDeviceEdit, Verb: "restart the agent",
		Requires: []string{agentproto.CapAgentRestart}, Cannot: "restart itself", What: "agent restarts",
		Platform: d.Platform, AuditAction: AuditAction, Details: map[string]any{"device": d.Name},
	})
}

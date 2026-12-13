package agentinstall

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/install"
)

// ResultEvent is a host's result of one of this package's actions, recorded in the transaction that stores it (the wiring adapts
// jobs.WinmodResultEvent). Params are the job's parameters without any secret.
type ResultEvent struct {
	Action  string
	Device  uuid.UUID
	Org     uuid.UUID
	Site    uuid.UUID
	OK      bool
	Data    json.RawMessage
	ErrCode string
	Params  []byte
}

func installIDOf(params []byte) (uuid.UUID, bool) {
	var p struct {
		InstallID string `json:"installId"`
	}
	if json.Unmarshal(params, &p) != nil {
		return uuid.Nil, false
	}
	id, err := uuid.Parse(p.InstallID)
	return id, err == nil
}

// OnResult is the hook a recorded result of the install's start, status and clean-up actions goes through. It runs in the recording
// transaction, so a result and its effect on the install are one write. A result that is not for an install of this host is ignored.
func (s *Service) OnResult(ctx context.Context, tx pgx.Tx, ev ResultEvent) error {
	switch ev.Action {
	case actionPreflight, actionSSHPreflight:
		return s.auditFailedCheck(ctx, tx, ev)
	case actionStart, actionSSHStart, actionStatus, actionCleanup, actionSSHCleanup:
	default:
		return nil
	}
	id, ok := installIDOf(ev.Params)
	if !ok {
		return nil
	}
	x, err := s.loadForUpdate(ctx, tx, id)
	if err != nil || x == nil || x.HostID != ev.Device {
		return err
	}
	actor := audit.SystemActor("agentinstall")
	switch ev.Action {
	case actionStart, actionSSHStart:
		return s.applyStart(ctx, tx, actor, x, ev)
	case actionStatus:
		if !ev.OK {
			return nil
		}
		return s.applyStatus(ctx, tx, actor, x, ev)
	default:
		if !ev.OK {
			return nil
		}
		return mergeDetail(ctx, tx, x.ID, map[string]any{"cleanupOffered": false})
	}
}

// auditFailedCheck writes one audit row for a check (preflight) that failed, in the transaction that records its result: the step, the
// code and the server address it tried, so a refusal that never became an install is still on record. A green check writes nothing. Every
// value is cut and matched against its form, since the guest wrote some of it.
func (s *Service) auditFailedCheck(ctx context.Context, tx pgx.Tx, ev ResultEvent) error {
	var r install.PreflightResult
	step, code, addr := "run", ev.ErrCode, ""
	if ev.OK {
		if json.Unmarshal(ev.Data, &r) != nil || r.OK {
			return nil //nolint:nilerr // a result that cannot be read, or a green one, is nothing to record
		}
		step, code, addr = r.Step, r.Code, r.Address
	}
	if !failureCode.MatchString(code) {
		code = "check_failed"
	}
	var p struct {
		VMID      string `json:"vmId"`
		ServerURL string `json:"serverUrl"`
	}
	_ = json.Unmarshal(ev.Params, &p)
	if addr == "" {
		addr = p.ServerURL
	}
	var host string
	if err := tx.QueryRow(ctx, `SELECT name FROM devices WHERE id = $1`, ev.Device).Scan(&host); err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return err
	}
	vm, _ := normGUID(p.VMID)
	return s.audit.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("agentinstall"), Action: hvaccess.AuditAgentInstallCheckFailed, Outcome: audit.Failure,
		OrganizationID: ev.Org, SiteID: ev.Site, DeviceID: ev.Device, TargetType: "hyperv_vm", TargetID: vm,
		Details: map[string]any{"step": cleanText(step, 40), "code": code, "address": cleanText(addr, 280), "vmId": vm, "host": cleanText(host, 256), "os": osOfAction(ev.Action)}})
}

func osOfAction(action string) string {
	if action == actionSSHPreflight {
		return hvaccess.GuestOSLinux
	}
	return hvaccess.GuestOSWindows
}

// applyStart handles the host's answer to the start: the installer runs in the guest on its own now, or nothing was started.
func (s *Service) applyStart(ctx context.Context, tx pgx.Tx, actor audit.Actor, x *Install, ev ResultEvent) error {
	if x.State != hvaccess.InstallStatePending && x.State != hvaccess.InstallStateStarting {
		return nil
	}
	if ev.OK {
		if _, err := tx.Exec(ctx, `UPDATE hyperv_agent_installs SET state = 'installing', updated_at = now() WHERE id = $1`, x.ID); err != nil {
			return err
		}
		return mergeDetail(ctx, tx, x.ID, map[string]any{"step": "start"})
	}
	// A refusal before anything was written leaves nothing to clean up; any other failure may have. install_failed is the one that says the
	// guest ran something.
	code := ev.ErrCode
	if !failureCode.MatchString(code) {
		code = "install_failed"
	}
	return s.end(ctx, tx, actor, x, hvaccess.InstallStateFailed, code, code == "install_failed")
}

// applyStatus handles the guest's progress as the host read it from the key-value data. It is untrusted: the step is matched against the
// fixed list, the code against its form, and a guest that is not running fails the install.
func (s *Service) applyStatus(ctx context.Context, tx pgx.Tx, actor audit.Actor, x *Install, ev ResultEvent) error {
	if x.State != hvaccess.InstallStateInstalling {
		return nil
	}
	var r install.StatusResult
	if json.Unmarshal(ev.Data, &r) != nil {
		return nil //nolint:nilerr // a result that is no status has nothing to apply
	}
	switch r.VMState {
	case "", "running", "running_critical", "paused", "starting":
	default:
		return s.end(ctx, tx, actor, x, hvaccess.InstallStateFailed, "guest_stopped", true)
	}
	if !r.Known || !knownStep(r.Step) {
		return nil
	}
	if r.Step == "failed" {
		code := r.Code
		if !failureCode.MatchString(code) {
			code = "install_failed"
		}
		return s.end(ctx, tx, actor, x, hvaccess.InstallStateFailed, code, true)
	}
	return mergeDetail(ctx, tx, x.ID, map[string]any{"step": r.Step, "progressKnown": true})
}

// OnEnroll is the enrollment hook (agents.Service.OnTokenEnrolled): when a computer enrolls with the token of an install, the install records
// the computer and its state is enrolled, and the VM is linked to it with the evidence "install_token_unconfirmed". The token's organization
// must be the host's, or nothing is linked and the install is "enrolled_unverified". The link becomes confirmed only when the serial number or
// a MAC matches the VM's (Tick). It runs in the enrollment's own transaction; a token that belongs to no install is none of its business.
func (s *Service) OnEnroll(ctx context.Context, tx pgx.Tx, e agents.TokenEnrollment) error {
	var id uuid.UUID
	if err := tx.QueryRow(ctx, `SELECT id FROM hyperv_agent_installs WHERE token_id = $1`, e.TokenID).Scan(&id); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	}
	x, err := s.loadForUpdate(ctx, tx, id)
	if err != nil || x == nil {
		return err
	}
	actor := audit.Actor{Type: audit.ActorAgent, ID: e.Device, Label: cleanText(e.Name, 100)}
	// Only an install that is waiting for its computer takes one. A canceled or ended install revoked its token, so this is a race at most.
	if x.State != hvaccess.InstallStateStarting && x.State != hvaccess.InstallStateInstalling && x.State != hvaccess.InstallStatePending {
		return nil
	}
	if e.Org != x.OrganizationID {
		// The computer landed in another organization than the VM's host: nothing is linked, and nothing is revoked beyond the token.
		if _, err := tx.Exec(ctx, `UPDATE hyperv_agent_installs SET state = 'enrolled_unverified', device_id = $2, failure_code = 'enrolled_unverified', updated_at = now() WHERE id = $1`, x.ID, e.Device); err != nil {
			return err
		}
		if err := revokeToken(ctx, tx, x.tokenID); err != nil {
			return err
		}
		x.State, x.FailureCode, x.Device = hvaccess.InstallStateEnrolledUnverified, "enrolled_unverified", &DeviceRef{ID: e.Device, Name: e.Name}
		return s.auditInstall(ctx, tx, actor, hvaccess.AuditAgentInstallEnrolled, x, map[string]any{"linked": false})
	}
	// A link whose computer is gone or no longer reports is a stale one: this install, which a person started on this very VM and whose
	// token the new computer just used, is newer evidence than it. The stale link is let go (its computer is never proposed for this VM
	// again) and the new computer takes its place. A link to a computer that is online stays, and a person checks (rc.39 proof 5b: the
	// install ended "enrolled_unverified" because of a removed or offline computer).
	freed, err := tx.Exec(ctx, `UPDATE hyperv_guests g SET refused = CASE WHEN g.guest_device_id IS NULL OR g.guest_device_id = ANY (g.refused) THEN g.refused ELSE array_append(g.refused, g.guest_device_id) END,
			guest_device_id = NULL, link_state = 'none', link_basis = ''
		WHERE g.host_device_id = $1 AND g.vm_id = $2 AND g.organization_id = $3 AND g.link_state = 'linked'
			AND (g.guest_device_id IS NULL OR NOT EXISTS (SELECT 1 FROM devices d WHERE d.id = g.guest_device_id AND d.agent_online_until > now()))`,
		x.HostID, x.VMID, x.OrganizationID)
	if err != nil {
		return err
	}
	tag, err := tx.Exec(ctx, `UPDATE hyperv_guests SET guest_device_id = $3, link_state = 'linked', link_basis = $4, decided_by = $5, decided_at = now()
		WHERE host_device_id = $1 AND vm_id = $2 AND organization_id = $6 AND link_state <> 'linked'`,
		x.HostID, x.VMID, e.Device, hvaccess.LinkEvidenceInstallTokenUnconfirmed, x.OperatorID, x.OrganizationID)
	if err != nil {
		return err
	}
	evidence := hvaccess.LinkEvidenceInstallTokenUnconfirmed
	state := hvaccess.InstallStateEnrolled
	linked := tag.RowsAffected() == 1
	if !linked {
		// The VM is linked to another computer already, or the host has not reported it: nothing is overwritten, and a person checks.
		evidence, state = "", hvaccess.InstallStateEnrolledUnverified
	}
	var ev any
	if evidence != "" {
		ev = evidence
	}
	if _, err := tx.Exec(ctx, `UPDATE hyperv_agent_installs SET state = $2, device_id = $3, link_evidence = $4, updated_at = now() WHERE id = $1`, x.ID, state, e.Device, ev); err != nil {
		return err
	}
	if err := mergeDetail(ctx, tx, x.ID, map[string]any{"enrolledAt": s.now().UTC().Format(time.RFC3339), "step": "installed"}); err != nil {
		return err
	}
	if !linked {
		if _, err := tx.Exec(ctx, `UPDATE hyperv_agent_installs SET failure_code = 'enrolled_unverified' WHERE id = $1`, x.ID); err != nil {
			return err
		}
	}
	if err := revokeToken(ctx, tx, x.tokenID); err != nil {
		return err
	}
	x.State, x.Device = state, &DeviceRef{ID: e.Device, Name: e.Name}
	return s.auditInstall(ctx, tx, actor, hvaccess.AuditAgentInstallEnrolled, x, map[string]any{"linked": linked, "evidence": evidence, "replacedStaleLink": freed.RowsAffected() > 0})
}

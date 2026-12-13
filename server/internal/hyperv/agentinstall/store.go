package agentinstall

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
)

// DeviceRef names a computer.
type DeviceRef struct {
	ID   uuid.UUID `json:"id"`
	Name string    `json:"name"`
}

// Install is one install as the API serves it. It holds no secret and no password: only what the table holds.
type Install struct {
	ID             uuid.UUID  `json:"id"`
	OrganizationID uuid.UUID  `json:"organizationId"`
	SiteID         uuid.UUID  `json:"siteId"`
	HostID         uuid.UUID  `json:"hostId"`
	HostName       string     `json:"hostName"`
	VMID           string     `json:"vmId"`
	VMName         string     `json:"vmName"`
	OS             string     `json:"os"`
	State          string     `json:"state"`
	Open           bool       `json:"open"`
	Step           string     `json:"step,omitempty"`
	ProgressKnown  bool       `json:"progressKnown"`
	FailureCode    string     `json:"failureCode,omitempty"`
	Address        string     `json:"address,omitempty"`
	CleanupOffered bool       `json:"cleanupOffered"`
	Device         *DeviceRef `json:"device"`
	LinkEvidence   string     `json:"linkEvidence,omitempty"`
	// OperatorID is who started it, for the person who may cancel it.
	OperatorID uuid.UUID  `json:"operatorId"`
	Mine       bool       `json:"mine"`
	CreatedAt  time.Time  `json:"createdAt"`
	UpdatedAt  time.Time  `json:"updatedAt"`
	EndedAt    *time.Time `json:"endedAt"`
	EnrolledAt *time.Time `json:"enrolledAt,omitempty"`

	// tokenID is kept for the service only.
	tokenID *uuid.UUID
	detail  map[string]any
}

const installColumns = `i.id, i.organization_id, i.site_id, i.host_device_id, h.name, i.vm_id, i.vm_name, i.os, i.state, i.operator_id,
	i.token_id, i.device_id, coalesce(g.name, ''), coalesce(i.link_evidence, ''), coalesce(i.failure_code, ''), i.detail, i.created_at, i.updated_at, i.ended_at`

const installFrom = ` FROM hyperv_agent_installs i JOIN devices h ON h.id = i.host_device_id LEFT JOIN devices g ON g.id = i.device_id`

func scanInstall(row pgx.Row, me uuid.UUID) (*Install, error) {
	var x Install
	var detail []byte
	var guest *uuid.UUID
	var guestName string
	err := row.Scan(&x.ID, &x.OrganizationID, &x.SiteID, &x.HostID, &x.HostName, &x.VMID, &x.VMName, &x.OS, &x.State, &x.OperatorID,
		&x.tokenID, &guest, &guestName, &x.LinkEvidence, &x.FailureCode, &detail, &x.CreatedAt, &x.UpdatedAt, &x.EndedAt)
	if err != nil {
		return nil, err
	}
	x.Open = isOpen(x.State)
	x.Mine = x.OperatorID == me
	if guest != nil {
		x.Device = &DeviceRef{ID: *guest, Name: guestName}
	}
	x.detail = map[string]any{}
	_ = json.Unmarshal(detail, &x.detail)
	x.Step, _ = x.detail["step"].(string)
	x.Address, _ = x.detail["address"].(string)
	x.ProgressKnown, _ = x.detail["progressKnown"].(bool)
	x.CleanupOffered, _ = x.detail["cleanupOffered"].(bool)
	if at, ok := x.detail["enrolledAt"].(string); ok {
		if t, err := time.Parse(time.RFC3339, at); err == nil {
			x.EnrolledAt = &t
		}
	}
	return &x, nil
}

// mergeDetail merges allowed keys into a row's detail in the transaction. Only the table's keys can be written (its check refuses others).
func mergeDetail(ctx context.Context, tx pgx.Tx, id uuid.UUID, kv map[string]any) error {
	b, err := json.Marshal(kv)
	if err != nil {
		return err
	}
	_, err = tx.Exec(ctx, `UPDATE hyperv_agent_installs SET detail = detail || $2::jsonb, updated_at = now() WHERE id = $1`, id, b)
	return err
}

// revokeToken ends a token's life at once. Revoking a revoked or a missing token changes nothing.
func revokeToken(ctx context.Context, tx pgx.Tx, id *uuid.UUID) error {
	if id == nil {
		return nil
	}
	_, err := tx.Exec(ctx, `UPDATE enrollment_tokens SET revoked_at = now() WHERE id = $1 AND revoked_at IS NULL`, *id)
	return err
}

// auditInstall writes one audit row of an install, on the host. It holds the install, the VM, the host, the operator and the guest's
// site, never a secret.
func (s *Service) auditInstall(ctx context.Context, tx pgx.Tx, actor audit.Actor, action string, x *Install, extra map[string]any) error {
	d := map[string]any{"install": x.ID.String(), "vmId": x.VMID, "vm": x.VMName, "host": x.HostName, "os": x.OS, "state": x.State}
	if x.FailureCode != "" {
		d["code"] = x.FailureCode
	}
	if x.Device != nil {
		d["device"] = x.Device.ID.String()
		d["deviceName"] = x.Device.Name
	}
	for k, v := range extra {
		d[k] = v
	}
	return s.audit.Write(ctx, tx, audit.Event{Actor: actor, Action: action, Outcome: audit.Success, OrganizationID: x.OrganizationID, SiteID: x.SiteID,
		DeviceID: x.HostID, TargetType: "hyperv_agent_install", TargetID: x.ID.String(), Details: d})
}

func (s *Service) loadForUpdate(ctx context.Context, tx pgx.Tx, id uuid.UUID) (*Install, error) {
	x, err := scanInstall(tx.QueryRow(ctx, `SELECT `+installColumns+installFrom+` WHERE i.id = $1 FOR UPDATE OF i`, id), uuid.Nil)
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, nil
	}
	return x, err
}

// end writes the end of an install: the state, the code, the time, the token revoked and one audit row. It is the one place an install
// ends, so every way of ending revokes the token. state is done, failed or canceled.
func (s *Service) end(ctx context.Context, tx pgx.Tx, actor audit.Actor, x *Install, state, code string, cleanup bool) error {
	if !isOpen(x.State) {
		return nil
	}
	x.State = state
	x.FailureCode = ""
	if code != "" {
		x.FailureCode = code
	}
	var codeArg any
	if x.FailureCode != "" {
		codeArg = x.FailureCode
	}
	if _, err := tx.Exec(ctx, `UPDATE hyperv_agent_installs SET state = $2, failure_code = $3, ended_at = now(), updated_at = now() WHERE id = $1`, x.ID, state, codeArg); err != nil {
		return err
	}
	if cleanup {
		if err := mergeDetail(ctx, tx, x.ID, map[string]any{"cleanupOffered": true}); err != nil {
			return err
		}
	}
	if err := revokeToken(ctx, tx, x.tokenID); err != nil {
		return err
	}
	if err := dropDiscovered(ctx, tx, x); err != nil {
		return err
	}
	action := hvaccess.AuditAgentInstallDone
	switch state {
	case hvaccess.InstallStateFailed:
		action = hvaccess.AuditAgentInstallFailed
	case hvaccess.InstallStateCanceled:
		action = hvaccess.AuditAgentInstallCancel
	}
	return s.auditInstall(ctx, tx, actor, action, x, nil)
}

// dropDiscovered removes the "discovered" computer record that MeshCentral's node sync made for this install's VM: a MeshAgent that connected
// before (or without) the EasyRMM agent enrolling makes a device with no EasyRMM agent, named as the guest, and the record stays for as long as the
// node does, so an install that failed, was canceled or was undone showed the owner a second, agent-less computer (rc.39 proof, d3e83615). Only a
// record made since the install began, in its site, with no EasyRMM agent and the VM's name, is taken; it is kept for the node's removal
// exactly as a forced removal keeps one (retired_devices), so MeshCentral drops the node and the sync does not make the record again.
func dropDiscovered(ctx context.Context, tx pgx.Tx, x *Install) error {
	if x.VMName == "" {
		return nil
	}
	const pick = `FROM devices d WHERE d.organization_id = $1 AND d.site_id = $2 AND d.agent_public_key IS NULL AND d.mesh_node_id IS NOT NULL AND NOT d.quick_assist
		AND d.created_at >= $3 AND (lower(d.name) = lower($4) OR lower(d.hostname) = lower($4))`
	if _, err := tx.Exec(ctx, `INSERT INTO retired_devices (device_id, organization_id, site_id, name, agent_public_key, mesh_node_id, expires_at, platform, mesh_may_remain)
		SELECT d.id, d.organization_id, d.site_id, d.name, NULL, d.mesh_node_id, now() + interval '90 days', d.platform, d.platform = 'windows' `+pick+``, x.OrganizationID, x.SiteID, x.CreatedAt, x.VMName); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `DELETE `+pick, x.OrganizationID, x.SiteID, x.CreatedAt, x.VMName)
	return err
}

package devices

import (
	"context"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
)

// The both-agents check (ADR-0096). The owner's rule: every managed computer
// has the EasyRMM agent and the EasyPatch agent, linked to the device. This
// is what the device page and the device list show of it, read from the
// links and installs patching keeps (easypatch_devices, easypatch_installs).

// States of a device's patching agent.
const (
	// PatchingLinked: the EasyPatch agent is linked to the device.
	PatchingLinked = "linked"
	// PatchingNotLinked: the engine has an agent for the device that is not
	// linked to it; Reason says why.
	PatchingNotLinked = "not_linked"
	// PatchingInstalling: an install is waiting for the device or running.
	PatchingInstalling = "installing"
	// PatchingInstallFailed: the last install failed; Reason says why.
	PatchingInstallFailed = "install_failed"
	// PatchingAbsent: no agent, and no install under way.
	PatchingAbsent = "missing"
	// PatchingNotApplicable: the device is not meant to have one (no
	// EasyRMM agent, a Quick Assist session, a platform without the agent, an organization that is
	// not patched, or patching stopped for the device).
	PatchingNotApplicable = "not_applicable"
)

// PatchingMissing is Query.PatchingAgent's one value: devices that should
// have a linked EasyPatch agent and do not.
const PatchingMissing = "missing"

// patchingMissingStates are the states PatchingMissing keeps.
var patchingMissingStates = []string{PatchingAbsent, PatchingNotLinked, PatchingInstalling, PatchingInstallFailed}

// PatchingAgent is a device's both-agents check.
type PatchingAgent struct {
	State string `json:"state"`
	// Reason says what is missing or wrong, in words; empty when linked.
	Reason string `json:"reason"`
}

// Missing reports whether the device should have a linked EasyPatch agent
// and does not.
func (p PatchingAgent) Missing() bool {
	for _, s := range patchingMissingStates {
		if p.State == s {
			return true
		}
	}
	return false
}

// PatchingAgentJoin joins the check to a query on devices d as pa (state,
// reason). It is the one place that decides the state.
const PatchingAgentJoin = `LEFT JOIN LATERAL (
		SELECT CASE
				WHEN d.enrolled_at IS NULL OR d.quick_assist OR d.platform NOT IN ('windows', 'linux') OR pao.organization_id IS NULL OR pax.device_id IS NOT NULL
					THEN 'not_applicable'
				WHEN pae.state = 'linked' THEN 'linked'
				WHEN pae.device_id IS NOT NULL THEN 'not_linked'
				WHEN pai.state IN ('waiting', 'sent') THEN 'installing'
				WHEN pai.state = 'failed' THEN 'install_failed'
				ELSE 'missing' END AS state,
			CASE
				WHEN d.enrolled_at IS NULL THEN 'The device has no EasyRMM agent.'
				WHEN d.quick_assist THEN 'A Quick Assist computer has a temporary agent for the session only.'
				WHEN d.platform NOT IN ('windows', 'linux') THEN 'The EasyPatch agent is for Windows and Linux only.'
				WHEN pao.organization_id IS NULL THEN 'The device''s organization is not patched.'
				WHEN pax.device_id IS NOT NULL THEN 'Patching is stopped for this device.'
				WHEN pae.state = 'linked' THEN ''
				WHEN pae.device_id IS NOT NULL THEN pae.reason
				WHEN pai.state = 'waiting' THEN coalesce(NULLIF(pai.note, ''), 'The install waits for the device''s next check-in.')
				WHEN pai.state = 'sent' THEN 'The device is installing the EasyPatch agent now.'
				WHEN pai.state = 'failed' THEN pai.error
				WHEN NOT pao.auto_install THEN 'The EasyPatch agent is not installed, and automatic installs are off for the organization.'
				ELSE 'The EasyPatch agent is not installed yet.' END AS reason
		FROM (SELECT 1) one
		LEFT JOIN easypatch_organizations pao ON pao.organization_id = d.organization_id
		LEFT JOIN easypatch_devices pae ON pae.device_id = d.id
		LEFT JOIN easypatch_installs pai ON pai.device_id = d.id
		LEFT JOIN easypatch_opt_outs pax ON pax.device_id = d.id
	) pa ON true`

// PatchingAgentOf reads a device's both-agents check.
func PatchingAgentOf(ctx context.Context, tx pgx.Tx, id uuid.UUID) (PatchingAgent, error) {
	var p PatchingAgent
	err := tx.QueryRow(ctx, `SELECT pa.state, pa.reason FROM devices d `+PatchingAgentJoin+` WHERE d.id = $1`, id).Scan(&p.State, &p.Reason)
	return p, err
}

package agents

import (
	"context"
	"errors"
	"net/netip"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
)

// Windows agent tamper protection (ADR-0116): the heartbeat answer carries the
// organization's verifier, the agent reports what was done to it, and the
// report opens the alert agent_tamper.

// KindAgentTamper is the alert's kind.
const KindAgentTamper = monitoring.KindAgentTamper

// TamperGrace is how long a device must check in without a new tamper report
// before its agent_tamper alert resolves.
const TamperGrace = 15 * time.Minute

// TamperPolicies gives a Windows device its organization's protection state
// (agentprotection.Service).
type TamperPolicies interface {
	Policy(ctx context.Context, org uuid.UUID) (*agentproto.TamperProtection, error)
}

// SetTamperPolicies has heartbeats carry the organizations' tamper
// protection; nil carries none.
func (s *Service) SetTamperPolicies(p TamperPolicies) { s.tamper = p }

// tamperPolicy is the state for a heartbeat answer. A Windows device whose
// organization has protection off is told so explicitly (Enabled false), so
// that turning it off in the console releases agents that were protected. nil
// means "no answer, keep what you hold": for a device that is not Windows,
// where the feature is not wired, or where the read failed. The agent must
// never read nil as "off", or a single failed read would unlock the fleet.
func (s *Service) tamperPolicy(ctx context.Context, d *Device, platform string) *agentproto.TamperProtection {
	if s.tamper == nil || platform != "windows" {
		return nil
	}
	p, err := s.tamper.Policy(ctx, d.OrganizationID)
	if err != nil {
		s.log.Warn("agents: reading the tamper protection failed", "error", err, "device_id", d.ID)
		return nil
	}
	if p == nil {
		return &agentproto.TamperProtection{Enabled: false}
	}
	return p
}

// resolveTamper closes the device's tamper alert once it has checked in for
// TamperGrace without a new report: the agent reports again at once when
// protection is undone, so quiet means intact.
func (s *Service) resolveTamper(ctx context.Context, d *Device) {
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE alerts SET status = 'resolved', resolved_at = now(), resolution = 'cleared'
			WHERE device_id = $1 AND kind = $2 AND status <> 'resolved'
			  AND last_value < extract(epoch FROM now() - make_interval(secs => $3))`,
			d.ID, KindAgentTamper, TamperGrace.Seconds())
		return err
	})
	if err != nil {
		s.log.Warn("agents: resolving the tamper alert failed", "error", err, "device_id", d.ID)
	}
}

// Tamper records an agent's report that its protection was attacked: audited
// and raised as the device's agent_tamper alert (critical).
func (s *Service) Tamper(ctx context.Context, d *Device, ip netip.Addr, rep agentproto.TamperReport) error {
	if !agentproto.ValidTamperKind(rep.Kind) {
		return ErrBadReport
	}
	if d.Retired {
		return nil
	}
	detail := clean(rep.Detail, 300)
	actor := clean(rep.Actor, 100)
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		r, err := lockDevice(ctx, tx, d.ID)
		if errors.Is(err, apperr.ErrNotFound) {
			return ErrUnknownDevice
		}
		if err != nil {
			return err
		}
		if err := s.openTamper(ctx, tx, d, rep.Kind, detail, actor); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: audit.Actor{Type: audit.ActorAgent, ID: d.ID, Label: d.Hostname, SourceIP: ip}, Action: "device.agent_tamper",
			Outcome: audit.Success, OrganizationID: r.org, SiteID: r.site, DeviceID: d.ID, TargetType: "device", TargetID: d.ID.String(),
			Details: map[string]any{"kind": rep.Kind, "detail": detail, "actor": actor, "at": clean(rep.At, 40)},
		})
	})
}

// tamperText says what a kind of report means, for the alert.
func tamperText(kind string) string {
	switch kind {
	case agentproto.TamperServiceStopped:
		return "the agent service was stopped"
	case agentproto.TamperServiceDisabled:
		return "the agent service was disabled"
	case agentproto.TamperServiceDeleted:
		return "the agent service was deleted"
	case agentproto.TamperProtectionReverted:
		return "the agent's protection was undone by hand"
	case agentproto.TamperUninstallBlocked:
		return "an uninstall was tried without a valid code"
	}
	return "the agent was uninstalled without a request"
}

// openTamper opens the device's agent_tamper alert, or refreshes the open one
// with the latest report. It runs in the caller's transaction.
func (s *Service) openTamper(ctx context.Context, tx pgx.Tx, d *Device, kind, detail, actor string) error {
	text := "Tampering: " + tamperText(kind)
	if detail != "" {
		text += " (" + detail + ")"
	}
	if actor != "" {
		text += ", by " + actor
	}
	_, err := tx.Exec(ctx, `INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at)
		VALUES (NULL, $1, 'Agent tampering', $2, NULL, 0, 'critical', 'agent', 'EasyRMM agent', left($3, 500),
			extract(epoch FROM now()), extract(epoch FROM now()), now())
		ON CONFLICT (device_id, subject) WHERE kind = 'agent_tamper' AND status <> 'resolved'
		DO UPDATE SET detail = excluded.detail, last_value = excluded.last_value`, d.ID, KindAgentTamper, text)
	return err
}

package hyperv

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/trust"
)

// The server's half of Hyper-V host trust (ADR-0115 section 2.3). The server keeps no table of grants: the host's registry is
// the truth, and hyperv.host_trust_status shows it. What the server adds is the part a host cannot see: that the other host is
// one of the same organization the caller may act on, what that host last reported of its own computer account, that no move
// between the two is open before a trust is ended, and an audit row on both hosts.

// trustPeerMaxAge is how old the other host's own report of its computer account may be when a trust is granted. The console
// reads it when the person picks the host.
const trustPeerMaxAge = 10 * time.Minute

// paramPeer is the server-only parameter that carries the other host as it reported itself.
const paramPeer = "_peer"

func isTrustChange(action string) bool {
	return action == trust.ActionGrant || action == trust.ActionRevoke
}

// trustData is what the check of a grant or a revoke keeps for its audit rows.
type trustData struct {
	peer     uuid.UUID
	peerSite uuid.UUID
	// peerKnown is false for a revoke whose other host is no longer a device of the organization.
	peerKnown bool
	peerName  string
	peerSID   string
}

func (s *Service) checkTrust(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest) (winmod.OperationCheck, error) {
	var none winmod.OperationCheck
	dev := req.Device
	peer, err := uuid.Parse(str(req.Params, "peerDeviceId"))
	if err != nil {
		return none, apperr.Invalid("params.peerDeviceId", "Name the other Hyper-V host.")
	}
	if peer == dev.ID {
		return none, apperr.Invalid("params.peerDeviceId", "The other host must be another computer.")
	}
	// Both hosts are locked in one order (their IDs sorted), as a pair's halves lock them.
	first, second := dev.ID, peer
	if peer.String() < dev.ID.String() {
		first, second = peer, dev.ID
	}
	for _, h := range []uuid.UUID{first, second} {
		if err := lockHost(ctx, tx, h); err != nil {
			return none, err
		}
	}
	if err := s.requireOnline(ctx, tx, dev.ID, "host_offline"); err != nil {
		return none, err
	}
	d := &trustData{peer: peer}
	p, err := s.checkReplicaPeerRecord(ctx, tx, req, peer)
	switch {
	case err == nil:
		d.peerKnown, d.peerSite, d.peerName = true, p.site, p.name
	case req.Action.Name == trust.ActionRevoke && peerGone(err):
		// A trust in a computer that has since been removed from EasyRMM must still be endable.
	default:
		return none, err
	}
	chk := winmod.OperationCheck{Data: d}
	if req.Action.Name == trust.ActionRevoke {
		var moving bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM hyperv_operations o WHERE o.settled_at IS NULL AND o.detail ? 'pairOpId'
			AND ((o.device_id = $1 AND $2 = ANY (o.peer_device_ids)) OR (o.device_id = $2 AND $1 = ANY (o.peer_device_ids))))`,
			dev.ID, peer).Scan(&moving); err != nil {
			return none, err
		}
		if moving {
			return none, apperr.Conflict("trust_in_use", "A move between these two hosts is still open, and it needs this trust. Finish or close it in Tasks, then end the trust.")
		}
		return chk, nil
	}
	seen, err := readTrustPeer(ctx, tx, peer)
	if err != nil {
		return none, err
	}
	d.peerSID = seen.SID
	chk.Inject = map[string]any{paramPeer: map[string]any{"name": seen.Name, "sid": seen.SID, "domain": seen.Domain}}
	return chk, nil
}

// peerGone says the refusal of checkReplicaPeerRecord is that the computer is not one of the organization's.
func peerGone(err error) bool {
	var e *apperr.Error
	return errors.As(err, &e) && e.Kind == apperr.KindInvalid
}

// readTrustPeer is the other host's own last report of itself, no older than trustPeerMaxAge.
func readTrustPeer(ctx context.Context, tx pgx.Tx, peer uuid.UUID) (trust.Peer, error) {
	var data []byte
	err := tx.QueryRow(ctx, `SELECT data FROM windows_module_snapshots
		WHERE device_id = $1 AND action = $2 AND params_hash = '' AND taken_at > now() - make_interval(secs => $3)`,
		peer, trust.ActionStatus, trustPeerMaxAge.Seconds()).Scan(&data)
	if errors.Is(err, pgx.ErrNoRows) {
		return trust.Peer{}, apperr.Conflict("trust_peer_unread", "The other host has not reported its computer account in the last few minutes. Wait until it is online and read, then try again. Nothing was changed.")
	}
	if err != nil {
		return trust.Peer{}, err
	}
	p, ok := trust.PeerFromStatus(json.RawMessage(data))
	if !ok {
		return trust.Peer{}, apperr.Conflict("trust_peer_unread", "The other host could not name its own computer account in Active Directory. Check that it is a domain member that reaches a domain controller. Nothing was changed.")
	}
	return p, nil
}

// recordTrust writes the request's audit row on both hosts; the framework's own rows are the granting host's alone.
func (s *Service) recordTrust(ctx context.Context, tx pgx.Tx, req winmod.OperationRequest, d *trustData, job uuid.UUID) error {
	action := "hyperv.trust_grant_requested"
	details := map[string]any{"jobId": job.String(), "host": req.Device.Name, "peer": d.peerName, "peerDeviceId": d.peer.String(), "grantId": str(req.Params, "grantId")}
	if req.Action.Name == trust.ActionRevoke {
		action = "hyperv.trust_revoke_requested"
	} else {
		hours, ok := intParam(req.Params, "hours")
		if !ok {
			hours = 4
		}
		details["hours"], details["peerSid"] = hours, d.peerSID
	}
	hosts := []struct{ device, site uuid.UUID }{{req.Device.ID, req.Device.Site}}
	if d.peerKnown {
		hosts = append(hosts, struct{ device, site uuid.UUID }{d.peer, d.peerSite})
	}
	for _, h := range hosts {
		if err := s.audit.Write(ctx, tx, audit.Event{Actor: req.Caller.Actor, Action: action, Outcome: audit.Success, OrganizationID: req.Device.Org,
			SiteID: h.site, DeviceID: h.device, TargetType: "hyperv_trust", TargetID: str(req.Params, "grantId"), Details: details}); err != nil {
			return err
		}
	}
	return nil
}

// auditExpiredTrusts records, once, each trust a host's own task ended since it was last read.
func (s *Service) auditExpiredTrusts(ctx context.Context, tx pgx.Tx, ev ResultEvent) error {
	var st trust.Status
	if err := json.Unmarshal(ev.Result.Data, &st); err != nil {
		return nil //nolint:nilerr // a result of a shape the server does not know records nothing
	}
	for _, e := range st.Ended {
		grant, err := uuid.Parse(e.GrantID)
		if err != nil || e.How != "expired" {
			continue
		}
		var seen bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM audit_log WHERE device_id = $1 AND action = 'hyperv.trust_expired' AND target_id = $2)`,
			ev.DeviceID, grant.String()).Scan(&seen); err != nil {
			return err
		}
		if seen {
			continue
		}
		var host string
		if err := tx.QueryRow(ctx, `SELECT name FROM devices WHERE id = $1`, ev.DeviceID).Scan(&host); err != nil {
			return err
		}
		details := map[string]any{"host": host, "peer": e.PeerName, "peerSid": e.PeerSID, "endedAt": e.EndedAt, "removed": e.Removed, "grantId": grant.String()}
		type on struct{ device, site uuid.UUID }
		hosts := []on{{ev.DeviceID, ev.SiteID}}
		if peer, err := uuid.Parse(e.PeerDeviceID); err == nil {
			var site uuid.UUID
			switch err := tx.QueryRow(ctx, `SELECT site_id FROM devices WHERE id = $1 AND organization_id = $2`, peer, ev.OrgID).Scan(&site); {
			case err == nil:
				hosts = append(hosts, on{peer, site})
			case !errors.Is(err, pgx.ErrNoRows):
				return err
			}
		}
		for _, h := range hosts {
			if err := s.audit.Write(ctx, tx, audit.Event{Actor: audit.SystemActor("hyperv"), Action: "hyperv.trust_expired", Outcome: audit.Success,
				OrganizationID: ev.OrgID, SiteID: h.site, DeviceID: h.device, TargetType: "hyperv_trust", TargetID: grant.String(), Details: details}); err != nil {
				return err
			}
		}
	}
	return nil
}

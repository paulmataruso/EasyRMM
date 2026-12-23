package relay

// The reconnect of a native session (ADR-0107, "Reconnect"). When the connection of a tunnel is lost, the same file may open
// another one. The rules (which ends allow it, for how long, how often, one tunnel at a time) are rdgw.Tickets; this file is
// what a reconnect opens: a new session row for the same person and target, with the rights and the target read again, the
// ordinary channel create after it, and its own close.

import (
	"context"
	"net/netip"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rdgw"
)

// ticketData is what the next session of a token is opened from: the first session's row and who holds it.
type ticketData struct {
	row        Session
	host       string
	webSession uuid.UUID
	dlAddress  string
	source     string
	// since is when the file first connected.
	since time.Time
	// armKey is the only client that may be answered, when the organization asks for the download's address.
	armKey AddrKey
}

func hashOf(b []byte) (h rdgw.TicketHash) {
	copy(h[:], b)
	return h
}

// remember records a token's first tunnel, before the checks that may still end it. A console with a temporary account may
// not reconnect: the account is deleted with its session.
func (s *Service) remember(ctx context.Context, hash rdgw.TicketHash, l *live, now time.Time) {
	d := ticketData{row: l.sess, host: l.host, webSession: l.webSession, dlAddress: l.downloadAddress(), since: now}
	_ = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT coalesce(source_address, '') FROM hyperv_relay_sessions WHERE id = $1`, l.id).Scan(&d.source)
	})
	if p, err := netip.ParseAddr(d.dlAddress); err == nil && s.sameAddressRequired(ctx, l.sess.OrganizationID) {
		d.armKey = KeyFor(p)
	}
	l.mu.Lock()
	l.since = now
	l.mu.Unlock()
	s.native.tickets.Opened(hash, l.id, d, now.Add(s.timings(ctx).max), l.sess.CredentialMode != hvaccess.CredentialModeTemporary)
	// The session may have ended meanwhile.
	if l.isClosed() {
		s.native.tickets.Ended(l.id, "")
	}
}

// reconnectNative opens the next session of a token whose tunnel was lost. It answers rdgw.ErrNoTicket for a token that never
// opened one, a *rdgw.ReconnectRefused when the rules say no, and a *NativeDenied (already audited) when the person or the
// target no longer passes.
func (s *Service) reconnectNative(ctx context.Context, hash rdgw.TicketHash, addr netip.Addr, clientName string) (*NativeSession, error) {
	next := uuid.New()
	var out *NativeSession
	err := s.native.tickets.Reconnect(ctx, hash, next, func(prev rdgw.Previous[ticketData]) error {
		l, err := s.reopenRow(ctx, prev, next, addr, clientName)
		if err != nil {
			return err
		}
		out = &NativeSession{s: s, l: l}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

// reopenRow makes the row of a reconnect, checks it as a first redemption is checked and also its target, and audits it.
func (s *Service) reopenRow(ctx context.Context, prev rdgw.Previous[ticketData], id uuid.UUID, addr netip.Addr, clientName string) (*live, error) {
	d, now := prev.Data, s.now()
	row := d.row
	row.ID, row.State, row.OpenedAt, row.ClosedAt, row.CloseReason, row.BytesIn, row.BytesOut = id, hvaccess.RelayStatePending, nil, nil, nil, nil, nil
	address := addr.String()
	row.ClientAddress, row.AddressMismatch = &address, d.dlAddress != "" && d.dlAddress != address
	extra := map[string]any{"previousSessionId": prev.Session.String(), "previousEnd": prev.Reason, "reconnect": prev.Number,
		"clientAddress": address, "clientName": clientName, "addressMismatch": row.AddressMismatch}
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, "hvrelay:"+row.DeviceID.String()); err != nil {
			return err
		}
		if row.VMID != "" {
			busy, err := vmBusy(ctx, tx, row.DeviceID, row.VMID)
			if err != nil {
				return err
			}
			if busy {
				return Refusal("vm_busy")
			}
		}
		if err := checkLimits(ctx, tx, row.DeviceID, row.OperatorID, row.OrganizationID, 0); err != nil {
			return err
		}
		var vmID *string
		if row.VMID != "" {
			vmID = &row.VMID
		}
		if _, err := tx.Exec(ctx, `INSERT INTO hyperv_relay_sessions (id, organization_id, site_id, device_id, vm_id, vm_name, kind, state, operator_id, web_session_id,
				credential_mode, purpose, guest_address, guest_port, source_address, created_at, front, gateway_redeemed_at, download_address, client_address,
				client_name, address_mismatch)
			VALUES ($1, $2, $3, $4, $5, $6, $7, 'pending', $8, $9, $10, $7, $11, $12, $13, $14, 'native', $15, $16, $17, $18, $19)`,
			id, row.OrganizationID, row.SiteID, row.DeviceID, vmID, row.VMName, row.Kind, row.OperatorID, d.webSession, row.CredentialMode, row.GuestAddress,
			row.GuestPort, d.source, row.CreatedAt, now, nullText(d.dlAddress), address, nullText(clientName), row.AddressMismatch); err != nil {
			return err
		}
		return s.writeAudit(ctx, tx, audit.Actor{Type: audit.ActorUser, ID: row.OperatorID, Label: row.Operator}, openAction(row.Kind), audit.Success, &row, d.host, extra)
	})
	if err != nil {
		if ae, ok := apperr.As(err); ok && (ae.Code == "relay_limit" || ae.Code == "vm_busy") {
			return nil, &NativeDenied{Reason: "unknown"}
		}
		return nil, err
	}
	l := s.register(&row, d.host, d.webSession, false, 0, 0, 0)
	l.mu.Lock()
	l.dlAddress, l.since = d.dlAddress, d.since
	l.mu.Unlock()
	denial, reason := s.reconnectChecks(ctx, l, addr)
	if denial != "" {
		extra["reason"] = denial
		s.gatewayAudit(ctx, l, hvaccess.AuditRdgwTunnelDenied, audit.Denied, extra)
		s.end(l, reason)
		return nil, &NativeDenied{Reason: denial}
	}
	s.gatewayAudit(ctx, l, hvaccess.AuditRdgwTunnelReconnect, audit.Success, extra)
	return l, nil
}

// reconnectChecks are a redemption's checks and, because time has passed, the target's: the module still on, the VM still in
// the inventory and running, a guest's address still its own. It answers the gateway denial and the row's close reason.
func (s *Service) reconnectChecks(ctx context.Context, l *live, addr netip.Addr) (denial, reason string) {
	if r := s.redeemChecks(ctx, l, addr); r != "" {
		return r, closeFor(r)
	}
	if l.sess.Kind != hvaccess.KindDeviceRDP && s.native.cfg.Modules != nil &&
		!s.native.cfg.Modules.Allowed(ctx, l.sess.OrganizationID, l.sess.SiteID, modules.HyperV) {
		return "feature_off", hvaccess.CloseFeatureOff
	}
	if r := s.targetVerdict(ctx, l); r != "" {
		return attachDenial(r), r
	}
	if l.sess.Kind == hvaccess.KindGuestRDP {
		if err := s.checkGuestTarget(ctx, l.sess.DeviceID, l.sess.VMID, addrFromPtr(l.sess.GuestAddress)); err != nil {
			if _, refused := apperr.As(err); !refused {
				s.log.Warn("hyperv relay: a guest's address could not be checked on reconnect", "session", l.id, "error", err)
			}
			return "device_moved", hvaccess.CloseNotConnected
		}
	}
	return "", ""
}

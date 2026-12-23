package relay

import (
	"context"
	"crypto/sha256"
	"errors"
	"net/netip"
	"os"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The native front end (ADR-0107): a session the operator's own Remote Desktop app reaches through the gateway. Its row is made
// at the download, holds the hash of a one-time gateway token (but see front_reconnect.go), and has no browser ticket. The gateway redeems the token at the
// tunnel create (RedeemNative), and at the channel create it attaches (NativeSession.Attach): the relay re-reads the rights,
// issues the agent's token, pushes the job for the session's kind and waits for the agent's stream.

var (
	// nativeWriteWait is how long a write to the client may block before the client counts as not reading (slow_viewer).
	nativeWriteWait = newTunable(hvaccess.NativeLimitWriteDeadlineSeconds * time.Second)
	// agentStreamWait is how long Attach waits for the agent's stream after the job was pushed.
	agentStreamWait = newTunable(hvaccess.NativeLimitAgentStreamWaitSeconds * time.Second)
)

// clientWriteReason is why a write to the native client failed: a client that stopped reading hit the write deadline, anything
// else is the client having gone.
func clientWriteReason(err error) string {
	if errors.Is(err, os.ErrDeadlineExceeded) {
		return hvaccess.CloseSlowViewer
	}
	return hvaccess.CloseClientClosed
}

// NativeDenied is the one error of RedeemNative and Attach. Reason is a code of hvaccess.GatewayDenials; the session's row (when
// there is one) is already closed and the denial already audited (rdgw.tunnel_denied), so the gateway only answers the client.
type NativeDenied struct{ Reason string }

func (d *NativeDenied) Error() string { return "relay: the gateway tunnel was denied: " + d.Reason }

// NativeInput is a download: the row of a native session. The token is the gateway's, minted by the caller; only its hash comes
// here. The caller has passed step-up. A native session takes no credential: the person types the account in the app.
type NativeInput struct {
	// Host is the Hyper-V host for a console or guest RDP session, or the computer itself for a device RDP session.
	Host uuid.UUID
	// VMID names the VM; a device RDP session has none.
	VMID string
	Kind string
	// Address, Port and Confirm name the guest of a guest_rdp session, as for the browser.
	Address string
	Port    int
	Confirm string
	// WebSession is the request's own session: the token and the session end with it.
	WebSession uuid.UUID
	// TokenHash is the SHA-256 of the gateway token; TokenExpires is when it stops working.
	TokenHash    []byte
	TokenExpires time.Time
	// DownloadAddress is where the download came from, kept to compare with the tunnel's address.
	DownloadAddress string
	// Temporary says a console's agent makes a temporary host account (A8); the row's credential mode is then temporary.
	Temporary bool
}

// NativeOpened is what a download answers about the row it made.
type NativeOpened struct {
	SessionID uuid.UUID
	// ExpiresAt is when the file stops working (the token's expiry).
	ExpiresAt time.Time
	// HardEndsAt is when the session would reach its longest allowed time if it opened now; the real clock starts at the connect.
	HardEndsAt time.Time
	Session    Session
}

// rdpDevice finds a computer for device RDP as the caller sees it: a Windows device in the caller's scope and the development
// scope, on which the caller holds device.remote_desktop. relayCapable is its agent's native.rdp_relay.v1.
func (s *Service) rdpDevice(ctx context.Context, c access.Caller, id uuid.UUID) (*hostRow, error) {
	var h hostRow
	var platform string
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id, organization_id, site_id, name, platform,
			coalesce(CASE WHEN agent_accepts_build IS NOT DISTINCT FROM coalesce(agent_sha256, agent_version) THEN agent_accepts END, '{}'::text[]) @> ARRAY[$2]::text[]
			FROM devices WHERE id = $1`, id, hvaccess.CapabilityRDPRelay).Scan(&h.id, &h.org, &h.site, &h.name, &platform, &h.relayCapable)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if platform != "windows" || !devscope.Allowed(h.org) || !c.Can(rbac.PermRemoteDesktop, rbac.Site(h.org, h.site)) {
		return nil, apperr.NotFound()
	}
	return &h, nil
}

// OpenNative makes the row of a native session at the download. It runs the checks the browser's open runs for the kind (the
// rights, the VM in the inventory and running, the linked guest, the relay capability, the limits) but not guacd's: a native
// session has no guacd. Nothing is pushed to the agent: that happens at the channel create. The row is pending and its token
// works until TokenExpires.
func (s *Service) OpenNative(ctx context.Context, c access.Caller, in NativeInput) (*NativeOpened, error) {
	if c.Principal == nil || c.IsSystem() {
		return nil, apperr.Forbidden()
	}
	now := s.now()
	if len(in.TokenHash) != sha256.Size || !in.TokenExpires.After(now) {
		return nil, apperr.Invalid("token", "Send the hash of a token that has not expired.")
	}
	o, err := validateRequest(OpenInput{Host: in.Host, VMID: in.VMID, WebSession: in.WebSession, Kind: in.Kind, Address: in.Address, Port: in.Port, Confirm: in.Confirm}, false)
	if err != nil {
		return nil, err
	}
	var h *hostRow
	if in.Kind == hvaccess.KindDeviceRDP {
		h, err = s.rdpDevice(ctx, c, in.Host)
	} else {
		h, err = s.host(ctx, c, in.Host)
	}
	if err != nil {
		return nil, err
	}
	deny := func(code string, err error) (*NativeOpened, error) {
		s.denied(ctx, c, h, in.Kind, o.vmID, code, map[string]any{"front": hvaccess.FrontNative})
		return nil, err
	}
	if !h.relayCapable {
		return deny("agent_too_old", Refusal("agent_too_old"))
	}
	platform, org, err := s.nativeSwitches(ctx, h.org)
	if err != nil {
		return nil, err
	}
	switch {
	case !platform:
		return deny("gateway_off", Refusal("gateway_off"))
	case !org:
		return deny("native_off", Refusal("native_off"))
	}
	var v *vm
	if in.Kind != hvaccess.KindDeviceRDP {
		var code string
		if v, _, _, code, err = s.authorize(ctx, c, h, in.Kind, o.vmID); err != nil {
			if code != "" {
				return deny(code, err)
			}
			return nil, err
		}
		if in.Kind == hvaccess.KindGuestRDP {
			if err := s.checkGuestTarget(ctx, h.id, o.vmID, o.addr); err != nil {
				if ae, ok := apperr.As(err); ok && ae.Code != "" {
					return deny(ae.Code, err)
				}
				return nil, err
			}
		}
	}
	id := uuid.New()
	row := &Session{ID: id, OrganizationID: h.org, SiteID: h.site, DeviceID: h.id, VMID: o.vmID, Kind: in.Kind, State: hvaccess.RelayStatePending,
		OperatorID: c.Principal.UserID, Operator: c.Actor.Label, CredentialMode: hvaccess.CredentialModeTyped, Front: hvaccess.FrontNative, CreatedAt: now, Mine: true}
	if in.Temporary {
		row.CredentialMode = hvaccess.CredentialModeTemporary
	}
	var vmID, vmName *string
	if v != nil {
		row.VMName = v.name
		vmID, vmName = &o.vmID, &v.name
	} else {
		name := ""
		vmName = &name
	}
	if in.Kind == hvaccess.KindGuestRDP {
		a, p := o.addr.String(), o.port
		row.GuestAddress, row.GuestPort = &a, &p
	}
	var replaced []uuid.UUID
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT pg_advisory_xact_lock(hashtextextended($1, 0))`, "hvrelay:"+h.id.String()); err != nil {
			return err
		}
		if vmID != nil {
			busy, err := vmBusy(ctx, tx, h.id, o.vmID)
			if err != nil {
				return err
			}
			if busy {
				return Refusal("vm_busy")
			}
			// The same web session's other console of this VM ends as replaced; another person's is taken over by the console
			// itself, as for the browser.
			if in.Kind == hvaccess.KindConsole {
				rows, err := tx.Query(ctx, `SELECT id FROM hyperv_relay_sessions WHERE device_id = $1 AND vm_id = $2 AND kind = $3 AND state <> 'closed' AND web_session_id = $4`,
					h.id, o.vmID, in.Kind, in.WebSession)
				if err != nil {
					return err
				}
				for rows.Next() {
					var sid uuid.UUID
					if err := rows.Scan(&sid); err != nil {
						rows.Close()
						return err
					}
					replaced = append(replaced, sid)
				}
				rows.Close()
				if err := rows.Err(); err != nil {
					return err
				}
			}
		}
		if err := checkLimits(ctx, tx, h.id, c.Principal.UserID, h.org, len(replaced)); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `INSERT INTO hyperv_relay_sessions (id, organization_id, site_id, device_id, vm_id, vm_name, kind, state, operator_id, web_session_id,
				credential_mode, purpose, guest_address, guest_port, source_address, created_at, front, gateway_token_hash, gateway_expires_at, download_address)
			VALUES ($1, $2, $3, $4, $5, $6, $7, 'pending', $8, $9, $17, $7, $10, $11, $12, $13, 'native', $14, $15, $16)`,
			id, h.org, h.site, h.id, vmID, vmName, in.Kind, c.Principal.UserID, in.WebSession, row.GuestAddress, row.GuestPort,
			addrText(c.Actor.SourceIP), now, in.TokenHash, in.TokenExpires, nullText(in.DownloadAddress), row.CredentialMode); err != nil {
			return err
		}
		return s.writeAudit(ctx, tx, c.Actor, openAction(in.Kind), audit.Success, row, h.name, map[string]any{"sourceAddress": addrText(c.Actor.SourceIP)})
	})
	if err != nil {
		if ae, ok := apperr.As(err); ok && (ae.Code == "relay_limit" || ae.Code == "vm_busy") {
			s.denied(ctx, c, h, in.Kind, o.vmID, ae.Code, map[string]any{"front": hvaccess.FrontNative})
		}
		return nil, err
	}
	for _, old := range replaced {
		s.endByID(ctx, old, hvaccess.CloseReplaced)
	}
	if in.Kind == hvaccess.KindConsole {
		// A new file for this console takes the place of an older one whose tunnel was lost.
		s.native.tickets.Spend(func(d ticketData) bool {
			return d.webSession == in.WebSession && d.row.DeviceID == h.id && d.row.VMID == o.vmID && d.row.Kind == in.Kind
		})
	}
	l := s.register(row, h.name, in.WebSession, false, 0, 0, 0)
	l.mu.Lock()
	l.dlAddress = in.DownloadAddress
	l.mu.Unlock()
	return &NativeOpened{SessionID: id, ExpiresAt: in.TokenExpires, HardEndsAt: now.Add(s.timings(ctx).max), Session: *row}, nil
}

func nullText(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

// nativeSwitches reads the two switches of the Remote Desktop app path: the platform's rdgw.enabled and the organization's
// native_enabled (both on by default).
func (s *Service) nativeSwitches(ctx context.Context, org uuid.UUID) (platform, orgOn bool, err error) {
	platform, orgOn = hvaccess.NativeDefaultRdgwEnabled, hvaccess.NativeDefaultNativeEnabled
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := s.readSetting(ctx, tx, SettingRdgwEnabled, &platform); err != nil {
			return err
		}
		err := tx.QueryRow(ctx, `SELECT native_enabled FROM rdp_org_settings WHERE organization_id = $1`, org).Scan(&orgOn)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	return platform, orgOn, err
}

// nativeEnabled says whether both switches are on.
func (s *Service) nativeEnabled(ctx context.Context, org uuid.UUID) (bool, error) {
	p, o, err := s.nativeSwitches(ctx, org)
	return p && o, err
}

// NativeSession is a redeemed session: the gateway's handle for one tunnel.
type NativeSession struct {
	s *Service
	l *live
}

// ID is the session's ID.
func (n *NativeSession) ID() uuid.UUID { return n.l.id }

// Organization is the organization the session was opened in, for the gateway's own settings.
func (n *NativeSession) Organization() uuid.UUID { return n.l.sess.OrganizationID }

// Close ends the session with a close reason of the contract (client_closed, client_lost, slow_viewer, protocol_violation and
// the others) and writes its audit row. A reason the contract does not list counts as client_closed. Safe to call twice.
func (n *NativeSession) Close(reason string) {
	if _, ok := hvaccess.CloseReasonFor(reason); !ok {
		reason = hvaccess.CloseClientClosed
	}
	n.s.end(n.l, reason)
}

// Watch takes the gateway's tunnel of this session: alive asks the client for an answer. A tunnel that gives none when its
// token is used again is ended as lost.
func (n *NativeSession) Watch(alive func(context.Context) bool) {
	n.s.native.tickets.Tunnel(n.l.id, alive, func() { n.s.end(n.l, hvaccess.CloseClientLost) })
}

// closeFor is the close reason a gateway denial leaves in the row. Most denials are close reasons by name.
func closeFor(denial string) string {
	switch denial {
	case "address_mismatch", "capability_missing", "expired":
		return hvaccess.CloseNotConnected
	}
	return denial
}

// RedeemNative is the redemption of the gateway's token (ADR-0107, "Redeeming"): one statement that finds the pending native
// row of this token hash, not expired, and empties the hash, so a second redemption matches nothing; then the checks in Go.
// Any failure closes the row with its reason, audits it and answers *NativeDenied. addr is the tunnel's client address and
// name the client's own name for itself (already cleaned).
func (s *Service) RedeemNative(ctx context.Context, tokenHash []byte, addr netip.Addr, clientName string) (*NativeSession, error) {
	now := s.now()
	var id uuid.UUID
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `UPDATE hyperv_relay_sessions SET gateway_token_hash = NULL, gateway_redeemed_at = $2, client_address = $3, client_name = $4,
				address_mismatch = (download_address IS NOT NULL AND download_address <> $3)
			WHERE gateway_token_hash = $1 AND state = 'pending' AND front = 'native' AND gateway_expires_at > $2 RETURNING id`,
			tokenHash, now, addr.String(), nullText(clientName)).Scan(&id)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, s.refuseRedeem(ctx, tokenHash, now)
	}
	if err != nil {
		return nil, err
	}
	l := s.get(id)
	if l == nil {
		// The row outlived the server that held it; the reaper closes it.
		s.endByID(ctx, id, hvaccess.CloseServerRestarted)
		return nil, &NativeDenied{Reason: "unknown"}
	}
	s.remember(ctx, hashOf(tokenHash), l, now)
	if reason := s.redeemChecks(ctx, l, addr); reason != "" {
		s.gatewayAudit(ctx, l, hvaccess.AuditRdgwTunnelDenied, audit.Denied, map[string]any{"reason": reason, "clientAddress": addr.String()})
		s.end(l, closeFor(reason))
		return nil, &NativeDenied{Reason: reason}
	}
	s.gatewayAudit(ctx, l, hvaccess.AuditRdgwTunnelOpen, audit.Success, map[string]any{"clientAddress": addr.String(), "clientName": clientName,
		"addressMismatch": l.downloadAddress() != "" && l.downloadAddress() != addr.String()})
	return &NativeSession{s: s, l: l}, nil
}

// refuseRedeem explains a redemption that matched no row. A token whose row is still pending but past its expiry is "expired"
// and closes the row at once; anything else (unknown, used, or the row's session ended) is "unknown": a used token's hash is gone
// by design.
func (s *Service) refuseRedeem(ctx context.Context, tokenHash []byte, now time.Time) error {
	var id uuid.UUID
	var expires time.Time
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id, gateway_expires_at FROM hyperv_relay_sessions WHERE gateway_token_hash = $1 AND state = 'pending' AND front = 'native'`, tokenHash).Scan(&id, &expires)
	})
	if err != nil || expires.After(now) {
		return &NativeDenied{Reason: "unknown"}
	}
	if l := s.get(id); l != nil {
		s.gatewayAudit(ctx, l, hvaccess.AuditRdgwTunnelDenied, audit.Denied, map[string]any{"reason": "expired"})
	}
	s.endByID(ctx, id, hvaccess.CloseNotConnected)
	return &NativeDenied{Reason: "expired"}
}

// downloadAddress is where the download came from, read from the row held with the session.
func (l *live) downloadAddress() string {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.dlAddress
}

// redeemChecks are the checks after the redemption statement: the person is active and the web session valid, the feature is
// on, the address matches when the organization asks, the rights rebuilt cover the session, and its device is in the
// organization with the capability. It returns the gateway denial, or "".
func (s *Service) redeemChecks(ctx context.Context, l *live, addr netip.Addr) string {
	now := s.now()
	switch s.signInVerdict(ctx, l, now) {
	case hvaccess.CloseUserDisabled:
		return "user_disabled"
	case hvaccess.CloseSessionRevoked:
		return "session_revoked"
	}
	if on, err := s.nativeEnabled(ctx, l.sess.OrganizationID); err == nil && !on {
		return "feature_off"
	}
	if s.sameAddressRequired(ctx, l.sess.OrganizationID) && l.downloadAddress() != "" && l.downloadAddress() != addr.String() {
		return "address_mismatch"
	}
	// The rights are read at once, whatever the last read: the person may have lost them since the download.
	switch s.rightsVerdict(ctx, l) {
	case hvaccess.CloseRightsRemoved:
		return "rights_removed"
	case hvaccess.CloseDeviceMoved:
		return "device_moved"
	}
	if l.sess.Kind == hvaccess.KindDeviceRDP {
		if d, err := s.currentDevice(ctx, l.sess.DeviceID); err == nil && !d.rdpCapable {
			return "capability_missing"
		}
	}
	l.lastRights.Store(now.UnixNano())
	return ""
}

// sameAddressRequired says the organization asks that the tunnel come from the address of the download.
func (s *Service) sameAddressRequired(ctx context.Context, org uuid.UUID) bool {
	on := hvaccess.NativeDefaultNativeSameAddress
	_ = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT native_same_address FROM rdp_org_settings WHERE organization_id = $1`, org).Scan(&on)
	})
	return on
}

// gatewayAudit writes one gateway audit row for a session: who, which session and device, and the extra fields. Never a secret.
func (s *Service) gatewayAudit(ctx context.Context, l *live, action string, outcome audit.Outcome, extra map[string]any) {
	ctx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
	defer cancel()
	details := map[string]any{"sessionId": l.id.String(), "kind": l.sess.Kind, "front": hvaccess.FrontNative}
	for k, v := range extra {
		details[k] = v
	}
	err := s.audit.Record(ctx, audit.Event{
		Actor:  audit.Actor{Type: audit.ActorUser, ID: l.sess.OperatorID, Label: l.sess.Operator},
		Action: action, OrganizationID: l.sess.OrganizationID, SiteID: l.sess.SiteID, DeviceID: l.sess.DeviceID,
		TargetType: "hyperv_relay_session", TargetID: l.id.String(), Outcome: outcome, Details: details,
	})
	if err != nil {
		s.log.Warn("hyperv relay: a gateway audit row could not be written", "error", err)
	}
}

// Attach runs at the channel create. It records the client's requested name and port (cleaned; the session's target is the
// token's, never these), reads the rights again, issues the agent's token (its 45 seconds start now), pushes the job for the
// session's kind, waits at most NativeLimitAgentStreamWaitSeconds for the agent's stream, opens the row and returns the client
// side of the joined pipe. A failure ends the session and answers *NativeDenied or the error.
func (n *NativeSession) Attach(ctx context.Context, requestedName string, requestedPort uint16) (Conn, error) {
	s, l := n.s, n.l
	if l.isClosed() {
		return nil, &NativeDenied{Reason: "unknown"}
	}
	switch reason := s.rightsVerdict(ctx, l); reason {
	case hvaccess.CloseRightsRemoved:
		s.end(l, reason)
		return nil, &NativeDenied{Reason: "rights_removed"}
	case hvaccess.CloseDeviceMoved:
		s.end(l, reason)
		return nil, &NativeDenied{Reason: "device_moved"}
	}
	if r := s.targetVerdict(ctx, l); r != "" {
		s.end(l, r)
		return nil, &NativeDenied{Reason: attachDenial(r)}
	}
	// A console with a temporary account had its agent told at the download (its password had to come back in the answer): the
	// channel create then only records the names and waits.
	early := l.jobPushed.Load()
	now := s.now()
	token, tokenHash := "", []byte(nil)
	if !early {
		var err error
		if token, tokenHash, err = newSecret(); err != nil {
			return nil, err
		}
	}
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE hyperv_relay_sessions SET agent_token_hash = CASE WHEN $6 THEN agent_token_hash ELSE $2 END,
				agent_issued_at = CASE WHEN $6 THEN agent_issued_at ELSE $3 END, requested_name = $4, requested_port = $5
			WHERE id = $1 AND state = 'pending' AND front = 'native' AND ($6 OR agent_token_hash IS NULL)`, l.id, tokenHash, now, nullText(cleanClientText(requestedName, hvaccess.NativeLimitResourceNameMax)), int(requestedPort), early)
		if err == nil && tag.RowsAffected() != 1 {
			return errors.New("the session is no longer waiting for its channel")
		}
		return err
	})
	if err != nil {
		s.end(l, hvaccess.CloseSetupTimeout)
		return nil, err
	}
	if !early {
		c, err := s.attachCaller(ctx, l)
		if err != nil {
			s.end(l, hvaccess.CloseSetupTimeout)
			return nil, err
		}
		openAction, _ := jobActions(l.sess.Kind)
		params := rdpRelayOpenParams(l.id, token)
		if l.sess.Kind != hvaccess.KindDeviceRDP {
			params = relayOpenParams(l.id, l.sess.Kind, l.sess.VMID, addrFromPtr(l.sess.GuestAddress), portFromPtr(l.sess.GuestPort), token, false, int(s.timings(ctx).max/time.Second))
		}
		l.jobPushed.Store(true)
		if err := s.jobs.Start(ctx, c, l.sess.DeviceID, openAction, params); err != nil {
			reason := "start_failed"
			if ae, ok := apperr.As(err); ok && len(ae.Code) <= 40 {
				reason = ae.Code
			}
			s.end(l, reason)
			return nil, err
		}
	}
	select {
	case <-l.agentReady:
	case <-l.ctx.Done():
		return nil, &NativeDenied{Reason: "unknown"}
	case <-ctx.Done():
		s.end(l, hvaccess.CloseClientClosed)
		return nil, ctx.Err()
	case <-time.After(agentStreamWait.Get()):
		s.end(l, hvaccess.CloseSetupTimeout)
		return nil, errors.New("the host's agent did not answer in time")
	}
	front := l.front.(*pipeFront)
	if err := s.markOpen(ctx, l); err != nil {
		s.log.Error("hyperv relay: marking a native session open failed", "session", l.id, "error", err)
		s.end(l, hvaccess.CloseSetupTimeout)
		return nil, err
	}
	// The longest time counts from the connect, not from the download; a reconnect counts from the first one.
	l.mu.Lock()
	if l.since.IsZero() {
		l.since = s.now()
	}
	since := l.since
	l.mu.Unlock()
	l.created.Store(since.UnixNano())
	s.wg.Add(1)
	go func() { defer s.wg.Done(); s.toAgent(l, front.Conn()) }()
	s.startPings(l)
	go s.watch(l)
	return front.clientConn(), nil
}

// attachCaller is the operator as the job's caller: rebuilt from the operator's current rights, with the tunnel's address as
// the source. The job's own permission and audit are the operator's, as for a browser session.
func (s *Service) attachCaller(ctx context.Context, l *live) (access.Caller, error) {
	c, err := s.cfg.Caller(ctx, l.sess.OperatorID)
	if err != nil {
		return access.Caller{}, err
	}
	c.Actor = audit.Actor{Type: audit.ActorUser, ID: l.sess.OperatorID, Label: l.sess.Operator}
	return c, nil
}

// attachDenial is the gateway denial for the reason a session's target failed its check at the channel create.
func attachDenial(reason string) string {
	switch reason {
	case hvaccess.CloseDeviceMoved, hvaccess.CloseVMMoved:
		return "device_moved"
	case hvaccess.CloseAgentLost:
		return "capability_missing"
	}
	return "unknown"
}

func addrFromPtr(p *string) netip.Addr {
	if p == nil {
		return netip.Addr{}
	}
	a, _ := netip.ParseAddr(*p)
	return a
}

func portFromPtr(p *int) int {
	if p == nil {
		return 0
	}
	return *p
}

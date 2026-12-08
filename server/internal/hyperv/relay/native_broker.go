package relay

// The broker (ADR-0107, "The interfaces"): what the gateway asks of the server. Armed says whether a request may be answered
// at all; Redeem turns a token into a session; the session's Attach joins the client to the host agent's stream.
//
// The types here mirror the gateway's (server/internal/rdgw: Broker, Session, Conn, Denied). The edge wiring adapts them,
// because the relay must not import the gateway package.

import (
	"context"
	"errors"
	"io"
	"net"
	"net/netip"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// AddrKey is a client's address as the gateway budgets it: an IPv4 address, or an IPv6 /64.
type AddrKey string

// KeyFor is the key of an address.
func KeyFor(a netip.Addr) AddrKey {
	a = a.Unmap()
	if a.Is4() {
		return AddrKey(a.String())
	}
	p, err := a.Prefix(64)
	if err != nil {
		return AddrKey(a.String())
	}
	return AddrKey(p.String())
}

// Denied is the one error of Redeem and Attach. Reason is a code of hvaccess.GatewayDenials; the broker has already audited it
// (rdgw.tunnel_denied) and closed the session.
type Denied struct{ Reason string }

func (d *Denied) Error() string { return "the gateway refused: " + d.Reason }

// Conn is the pipe to the host agent's stream, as the gateway sees it (G3's reading): the gateway writes what the client sent,
// toward the target, and reads what the target has for the client. The write deadline is how it notices a relay that stops reading.
type Conn interface {
	io.ReadWriteCloser
	SetWriteDeadline(time.Time) error
}

// armedCacheTTL is how long Armed trusts its last look at the database: unarmed requests are unauthenticated, so they must not
// each cost a query.
const armedCacheTTL = 2 * time.Second

type armedEntry struct {
	// key is the download's address key when the organization asks for the same address; empty when any address may use the file.
	key AddrKey
}

type armedCache struct {
	mu      sync.Mutex
	at      time.Time
	enabled bool
	entries []armedEntry
}

func (a *armedCache) reset() {
	a.mu.Lock()
	a.at = time.Time{}
	a.mu.Unlock()
}

// Armed says whether a native token is outstanding that this client key may use: the count of unexpired pending native rows
// and, for an organization that asks for the same address, their download keys. False means a 404 before any upgrade. It is
// false when the gateway is off, and when the database cannot be read.
func (s *Service) Armed(key AddrKey) bool {
	a := &s.native.armed
	a.mu.Lock()
	defer a.mu.Unlock()
	if now := s.now(); a.at.IsZero() || now.Sub(a.at) > armedCacheTTL {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		a.enabled, a.entries = false, nil
		err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
			st, err := s.nativeSettingsTx(ctx, tx)
			if err != nil || !st.Enabled {
				return err
			}
			a.enabled = true
			rows, err := tx.Query(ctx, `SELECT coalesce(r.download_address, ''), coalesce(o.native_same_address, false), coalesce(o.native_enabled, true)
				FROM hyperv_relay_sessions r LEFT JOIN rdp_org_settings o ON o.organization_id = r.organization_id
				WHERE r.state = 'pending' AND r.front = 'native' AND r.gateway_token_hash IS NOT NULL AND r.gateway_expires_at > now()`)
			if err != nil {
				return err
			}
			defer rows.Close()
			for rows.Next() {
				var addr string
				var same, on bool
				if err := rows.Scan(&addr, &same, &on); err != nil {
					return err
				}
				if !on {
					continue
				}
				e := armedEntry{}
				if same {
					if p, perr := netip.ParseAddr(addr); perr == nil {
						e.key = KeyFor(p)
					} else {
						e.key = AddrKey("\x00unknown")
					}
				}
				a.entries = append(a.entries, e)
			}
			return rows.Err()
		})
		if err != nil {
			s.log.Warn("hyperv relay: the gateway's arming could not be read", "error", err)
			a.enabled, a.entries = false, nil
		}
		a.at = now
	}
	if !a.enabled {
		return false
	}
	for _, e := range a.entries {
		if e.key == "" || e.key == key {
			return true
		}
	}
	return false
}

// nativeSettingsTx is NativeSettings inside a transaction.
func (s *Service) nativeSettingsTx(ctx context.Context, tx pgx.Tx) (NativeSettings, error) {
	out := NativeSettings{Enabled: hvaccess.NativeDefaultRdgwEnabled, TokenSeconds: hvaccess.NativeLimitTokenSecondsDefault}
	var on bool
	if ok, err := s.readSetting(ctx, tx, SettingGatewayEnabled, &on); err != nil {
		return out, err
	} else if ok {
		out.Enabled = on
	}
	return out, nil
}

// nativeRow is what a redeemed token names.
type nativeRow struct {
	id, org, site, device, operator, web uuid.UUID
	vmID, vmName, kind, mode             string
	guestAddr                            *string
	guestPort                            *int
	downloadAddr                         string
}

// Redeem is the one statement that spends a token, and the checks after it. A used token matches nothing. A failure is a *Denied;
// every failure after the token matched a session closes that session, and every one but a malformed or unknown token is audited
// with the session (rdgw.tunnel_denied). The token is never in an audit row, a log or an error.
func (s *Service) Redeem(ctx context.Context, token string, addr netip.Addr, clientName string) (*NativeSession, error) {
	if !validToken(token) {
		return nil, &Denied{Reason: "malformed"}
	}
	key := KeyFor(addr)
	hash := hashText(token)
	st, err := s.NativeSettings(ctx)
	if err != nil {
		return nil, err
	}
	if !st.Enabled {
		return nil, &Denied{Reason: "feature_off"}
	}
	clientName = cleanClientText(clientName, hvaccess.NativeLimitClientNameMax)
	var r nativeRow
	found := false
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `UPDATE hyperv_relay_sessions SET gateway_token_hash = NULL, gateway_redeemed_at = now(), client_address = $2, client_name = $3
			WHERE gateway_token_hash = $1 AND state = 'pending' AND front = 'native' AND gateway_expires_at > now()
			RETURNING id, organization_id, site_id, device_id, operator_id, web_session_id, coalesce(vm_id, ''), vm_name, kind, credential_mode, guest_address, guest_port,
				coalesce(download_address, '')`, hash, addr.String(), nullEmpty(clientName))
		if err != nil {
			return err
		}
		defer rows.Close()
		if rows.Next() {
			found = true
			return rows.Scan(&r.id, &r.org, &r.site, &r.device, &r.operator, &r.web, &r.vmID, &r.vmName, &r.kind, &r.mode, &r.guestAddr, &r.guestPort, &r.downloadAddr)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	if !found {
		return nil, s.unmatched(ctx, hash, key)
	}
	s.rememberUsed(hash, r.id)
	l := s.get(r.id)
	if l == nil {
		// The session is not in memory (the server restarted since the download): nothing can be attached to.
		return nil, s.refuse(ctx, &r, addr, clientName, "unknown", hvaccess.CloseServerRestarted)
	}
	c, reason := s.nativeCaller(ctx, &r, addr)
	if reason != "" {
		return nil, s.refuse(ctx, &r, addr, clientName, reason, "")
	}
	if reason = s.nativeVerdict(ctx, c, &r); reason != "" {
		return nil, s.refuse(ctx, &r, addr, clientName, reason, "")
	}
	mismatch := false
	if dl, perr := netip.ParseAddr(r.downloadAddr); perr == nil && KeyFor(dl) != key {
		mismatch = true
	} else if perr != nil {
		mismatch = true
	}
	if mismatch {
		set, err := s.OrgNative(ctx, r.org)
		if err != nil {
			return nil, err
		}
		if set.SameAddress {
			return nil, s.refuse(ctx, &r, addr, clientName, "address_mismatch", "")
		}
		if err := s.markMismatch(ctx, r.id); err != nil {
			return nil, err
		}
	}
	ns := &NativeSession{s: s, l: l, r: r, c: c, addr: addr}
	if r.guestAddr != nil {
		ns.guestAddr, _ = netip.ParseAddr(*r.guestAddr)
	}
	s.tunnelAudit(ctx, audit.Success, hvaccess.AuditRdgwTunnelOpen, &r, addr, clientName, map[string]any{"addressMismatch": mismatch})
	return ns, nil
}

func nullEmpty(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

// cleanClientText strips Unicode control and format characters, keeps at most n characters, and drops the rest: what a client
// calls itself is shown to operators and written to the audit log.
func cleanClientText(s string, n int) string {
	var b strings.Builder
	count := 0
	for _, r := range s {
		if unicode.Is(unicode.Cc, r) || unicode.Is(unicode.Cf, r) || r == unicode.ReplacementChar {
			continue
		}
		if count++; count > n {
			break
		}
		b.WriteRune(r)
	}
	return b.String()
}

// rememberUsed keeps a spent token's hash for as long as a token can live, so a second use is told from an unknown token.
func (s *Service) rememberUsed(hash []byte, session uuid.UUID) {
	var k [32]byte
	copy(k[:], hash)
	now := s.now()
	s.native.mu.Lock()
	defer s.native.mu.Unlock()
	if s.native.used == nil {
		s.native.used = map[[32]byte]usedToken{}
	}
	for h, u := range s.native.used {
		if now.After(u.until) {
			delete(s.native.used, h)
		}
	}
	s.native.used[k] = usedToken{session: session, until: now.Add(time.Duration(hvaccess.NativeLimitTokenSecondsMax+60) * time.Second)}
}

// unmatched is the answer for a token that matched no pending session: used (a second tunnel with the same token, or a token
// after its session ended), expired, or unknown. A used or expired one is audited with its session; unknown ones are one
// aggregated row per client key per 10 minutes.
func (s *Service) unmatched(ctx context.Context, hash []byte, key AddrKey) error {
	var k [32]byte
	copy(k[:], hash)
	s.native.mu.Lock()
	u, wasUsed := s.native.used[k]
	s.native.mu.Unlock()
	if wasUsed && s.now().Before(u.until) {
		s.auditByID(ctx, u.session, "used", key)
		return &Denied{Reason: "used"}
	}
	var id uuid.UUID
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id FROM hyperv_relay_sessions WHERE gateway_token_hash = $1 AND front = 'native'`, hash).Scan(&id)
	})
	switch {
	case err == nil:
		s.auditByID(ctx, id, "expired", key)
		return &Denied{Reason: "expired"}
	case !errors.Is(err, pgx.ErrNoRows):
		return err
	}
	s.unknownToken(ctx, key)
	return &Denied{Reason: "unknown"}
}

// unknownToken counts an unknown token and writes one audit row per key per 10 minutes, with the count since the last.
func (s *Service) unknownToken(ctx context.Context, key AddrKey) {
	now := s.now()
	s.native.mu.Lock()
	if s.native.unknown == nil {
		s.native.unknown, s.native.unknownN = map[AddrKey]time.Time{}, map[AddrKey]int{}
	}
	if len(s.native.unknown) > 10000 {
		clear(s.native.unknown)
		clear(s.native.unknownN)
	}
	s.native.unknownN[key]++
	last, seen := s.native.unknown[key]
	if seen && now.Sub(last) < time.Duration(hvaccess.NativeLimitUnknownTokenAuditMinutes)*time.Minute {
		s.native.mu.Unlock()
		return
	}
	n := s.native.unknownN[key]
	s.native.unknown[key], s.native.unknownN[key] = now, 0
	s.native.mu.Unlock()
	err := s.audit.Record(ctx, audit.Event{Actor: audit.SystemActor("rdgw"), Action: hvaccess.AuditRdgwUnknownToken, TargetType: "client", TargetID: string(key),
		Outcome: audit.Denied, Details: map[string]any{"client": string(key), "attempts": n}})
	if err != nil {
		s.log.Warn("hyperv relay: an unknown token could not be audited", "error", err)
	}
}

// AuditLockout writes the one row of a client key's lockout (the gateway counts the failures and decides).
func (s *Service) AuditLockout(ctx context.Context, key AddrKey, failures int) {
	err := s.audit.Record(ctx, audit.Event{Actor: audit.SystemActor("rdgw"), Action: hvaccess.AuditRdgwLockout, TargetType: "client", TargetID: string(key),
		Outcome: audit.Denied, Details: map[string]any{"client": string(key), "failures": failures, "minutes": hvaccess.NativeLimitLockoutMinutes}})
	if err != nil {
		s.log.Warn("hyperv relay: a lockout could not be audited", "error", err)
	}
}

// auditByID writes rdgw.tunnel_denied for a token that matched a session that cannot be used (used or expired). The session
// itself is left as it is: a used one is open or closed already, an expired one is reaped.
func (s *Service) auditByID(ctx context.Context, id uuid.UUID, reason string, key AddrKey) {
	var r nativeRow
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id, organization_id, site_id, device_id, operator_id, web_session_id, coalesce(vm_id, ''), vm_name, kind, credential_mode, guest_address, guest_port,
			coalesce(download_address, '') FROM hyperv_relay_sessions WHERE id = $1`, id).Scan(&r.id, &r.org, &r.site, &r.device, &r.operator, &r.web, &r.vmID, &r.vmName, &r.kind,
			&r.mode, &r.guestAddr, &r.guestPort, &r.downloadAddr)
	})
	if err != nil {
		return
	}
	s.tunnelAudit(ctx, audit.Denied, hvaccess.AuditRdgwTunnelDenied, &r, netip.Addr{}, "", map[string]any{"reason": reason, "client": string(key)})
}

// tunnelAudit writes an rdgw.* row for a session: who, the client's address and name (cleaned), and no secret.
func (s *Service) tunnelAudit(ctx context.Context, outcome audit.Outcome, action string, r *nativeRow, addr netip.Addr, name string, extra map[string]any) {
	details := map[string]any{"sessionId": r.id.String(), "kind": r.kind, "clientAddress": addrText(addr), "clientName": name}
	for k, v := range extra {
		details[k] = v
	}
	err := s.audit.Record(ctx, audit.Event{Actor: audit.Actor{Type: audit.ActorUser, ID: r.operator, SourceIP: addr}, Action: action, OrganizationID: r.org, SiteID: r.site,
		DeviceID: r.device, TargetType: "remote_session", TargetID: r.id.String(), Outcome: outcome, Details: details})
	if err != nil {
		s.log.Warn("hyperv relay: a gateway row could not be audited", "error", err)
	}
}

// refuse ends a redeemed session that cannot be used: it audits the reason, closes the row and tells the gateway.
func (s *Service) refuse(ctx context.Context, r *nativeRow, addr netip.Addr, clientName, reason, closeAs string) error {
	s.tunnelAudit(ctx, audit.Denied, hvaccess.AuditRdgwTunnelDenied, r, addr, clientName, map[string]any{"reason": reason})
	if closeAs == "" {
		closeAs = closeReasonFor(reason)
	}
	s.endByID(ctx, r.id, closeAs)
	return &Denied{Reason: reason}
}

// closeReasonFor is the close reason a denial is recorded under.
func closeReasonFor(denial string) string {
	switch denial {
	case "capability_missing":
		return "agent_too_old"
	case "unknown", "unarmed", "malformed":
		return hvaccess.CloseNotConnected
	}
	return denial
}

// markMismatch records that the client came from another address than the download.
func (s *Service) markMismatch(ctx context.Context, id uuid.UUID) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE hyperv_relay_sessions SET address_mismatch = true WHERE id = $1`, id)
		return err
	})
}

// nativeCaller rebuilds the person's access from the session: the user must be active and the web session neither revoked nor
// past its absolute expiry (the 2-hour idle expiry is not checked, on purpose). The reason is a denial code.
func (s *Service) nativeCaller(ctx context.Context, r *nativeRow, addr netip.Addr) (access.Caller, string) {
	var status, email string
	var revoked bool
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT u.status, u.email, coalesce(s.revoked_at IS NOT NULL OR s.expires_at <= now(), true) FROM users u
			LEFT JOIN sessions s ON s.id = $2 AND s.user_id = u.id WHERE u.id = $1`, r.operator, r.web).Scan(&status, &email, &revoked)
	})
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		return access.Caller{}, "user_disabled"
	case err != nil:
		return access.Caller{}, "rights_removed"
	case status != "active":
		return access.Caller{}, "user_disabled"
	case revoked:
		return access.Caller{}, "session_revoked"
	}
	if s.native.cfg.Principals == nil || s.native.cfg.ScopeOf == nil {
		return access.Caller{}, "rights_removed"
	}
	p, err := s.native.cfg.Principals.LoadPrincipal(ctx, r.operator)
	if err != nil || p == nil {
		return access.Caller{}, "rights_removed"
	}
	return access.User(p, s.native.cfg.ScopeOf(p), audit.Actor{Type: audit.ActorUser, ID: r.operator, Label: email, SourceIP: addr}), ""
}

// nativeVerdict is the rights and target checks a tunnel makes again, and the reason (a denial code) when one fails: the
// switches, the device in its organization, the person's rights at the device's site (the console's too), the linked guest, and
// the agent's capability.
func (s *Service) nativeVerdict(ctx context.Context, c access.Caller, r *nativeRow) string {
	st, err := s.NativeSettings(ctx)
	if err != nil || !st.Enabled {
		return "feature_off"
	}
	set, err := s.OrgNative(ctx, r.org)
	if err != nil || !set.Enabled {
		return "feature_off"
	}
	var org, site uuid.UUID
	var platform string
	var rdpCap, relayCap bool
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id, platform, `+acceptsExpr+` ARRAY[$2]::text[], `+acceptsExpr+` ARRAY[$3]::text[]
			FROM devices WHERE id = $1`, r.device, hvaccess.CapabilityRDPRelay, hvaccess.CapabilityRelay).Scan(&org, &site, &platform, &rdpCap, &relayCap)
	})
	switch {
	case errors.Is(err, pgx.ErrNoRows), err == nil && (org != r.org || platform != "windows"):
		return "device_moved"
	case err != nil:
		return "rights_removed"
	case !devscope.Allowed(org):
		return "rights_removed"
	}
	at := rbac.Site(org, site)
	if !c.Can(rbac.PermRemoteDesktop, at) || (r.kind == hvaccess.KindConsole && !c.Can(rbac.PermHyperVConsole, at)) {
		return "rights_removed"
	}
	if r.kind == hvaccess.KindDeviceRDP {
		if !rdpCap {
			return "capability_missing"
		}
		return ""
	}
	if s.native.cfg.Modules != nil && !s.native.cfg.Modules.Allowed(ctx, org, site, modules.HyperV) {
		return "feature_off"
	}
	if !relayCap {
		return "capability_missing"
	}
	if _, err := s.inventoryVM(ctx, r.device, r.vmID); err != nil {
		return "device_moved"
	}
	gid, linked, err := s.guests.LinkedGuest(ctx, r.device, r.vmID)
	switch {
	case err != nil:
		return "rights_removed"
	case !linked:
		return ""
	}
	var gorg, gsite uuid.UUID
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id FROM devices WHERE id = $1`, gid).Scan(&gorg, &gsite)
	})
	switch {
	case err != nil || gorg != r.org:
		return "device_moved"
	case !c.Can(rbac.PermRemoteDesktop, rbac.Site(gorg, gsite)) || !devscope.Allowed(gorg):
		return "rights_removed"
	}
	return ""
}

// acceptsExpr is the SQL for whether the device's agent, as it last polled, lists a capability: the text after it is the array.
const acceptsExpr = `coalesce(CASE WHEN agent_accepts_build IS NOT DISTINCT FROM coalesce(agent_sha256, agent_version) THEN agent_accepts END, '{}'::text[]) @>`

// NativeSession is a redeemed token: one session the gateway may take through tunnel auth and channel create.
type NativeSession struct {
	s    *Service
	l    *live
	r    nativeRow
	c    access.Caller
	addr netip.Addr

	guestAddr netip.Addr

	mu     sync.Mutex
	attach bool
}

// ID is the session's ID.
func (n *NativeSession) ID() uuid.UUID { return n.r.id }

// Auth answers tunnel auth: the redirection flags and the idle timeout the organization's settings give. A console redirects
// nothing; the others turn drives, printers, ports and PnP off, and the clipboard follows the organization's setting. The
// client enforces them.
func (n *NativeSession) Auth(ctx context.Context) (redirFlags uint32, idleTimeoutMinutes uint32, err error) {
	flags := hvaccess.RedirDisableDrive | hvaccess.RedirDisablePrinter | hvaccess.RedirDisablePort | hvaccess.RedirDisablePnp
	if n.r.kind == hvaccess.KindConsole || !n.l.clipboard {
		flags |= hvaccess.RedirDisableClipboard
	}
	return flags, uint32(hvaccess.NativeLimitIdleTimeoutMinutes), nil //nolint:gosec // a small constant
}

// Attach runs at channel create. It records the client's requested name and port (cleaned) and ignores them, checks the rights
// again, makes the agent's token, pushes the job for the session's kind (a console with a temporary account has its agent
// already), waits for the agent's stream, and returns the client's end of the pipe joined to it.
func (n *NativeSession) Attach(ctx context.Context, requestedName string, requestedPort uint16) (Conn, error) {
	s, l := n.s, n.l
	n.mu.Lock()
	if n.attach {
		n.mu.Unlock()
		return nil, &Denied{Reason: "protocol"}
	}
	n.attach = true
	n.mu.Unlock()
	name := cleanClientText(requestedName, hvaccess.NativeLimitResourceNameMax)
	if err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE hyperv_relay_sessions SET requested_name = $2, requested_port = $3 WHERE id = $1`, n.r.id, nullEmpty(name), int(requestedPort))
		return err
	}); err != nil {
		return nil, err
	}
	if reason := s.nativeVerdict(ctx, n.c, &n.r); reason != "" {
		return nil, s.refuse(ctx, &n.r, n.addr, "", reason, "")
	}
	l.mu.Lock()
	early := l.agent != nil
	l.mu.Unlock()
	if !early {
		if err := s.startAgent(ctx, n.c, l, &n.r, n.guestAddr, false, 0); err != nil {
			return nil, err
		}
	}
	wait := time.Duration(hvaccess.NativeLimitAgentStreamWaitSeconds) * time.Second
	select {
	case <-l.agentReady:
	case <-l.ctx.Done():
		return nil, errors.New("the session ended")
	case <-ctx.Done():
		s.end(l, hvaccess.CloseClientClosed)
		return nil, ctx.Err()
	case <-time.After(wait):
		s.end(l, hvaccess.CloseSetupTimeout)
		return nil, errors.New("the host's agent did not answer in time")
	}
	client, server := net.Pipe()
	l.raw.set(server)
	close(l.rawReady)
	go s.toAgent(l, server)
	if err := s.markOpen(ctx, l); err != nil {
		s.end(l, hvaccess.CloseSetupTimeout)
		return nil, err
	}
	s.startPings(l)
	return client, nil
}

// startPings keeps the agent's stream alive with the server's ping every 10 seconds, once for a session.
func (s *Service) startPings(l *live) {
	if l.pinging.CompareAndSwap(false, true) {
		s.wg.Go(func() { s.pingAgent(l) })
	}
}

// Close ends the session with a close reason of the contract; the end writes the row and the close audit row. Safe to call twice.
func (n *NativeSession) Close(reason string, bytesIn, bytesOut int64) {
	if _, ok := hvaccess.CloseReasonFor(reason); !ok {
		reason = hvaccess.CloseClientClosed
	}
	n.s.end(n.l, reason)
}

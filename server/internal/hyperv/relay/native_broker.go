package relay

// The broker (ADR-0107, "The interfaces"): what the gateway asks of the server. Armed says whether a request may be answered
// at all; Redeem turns a token into a session; the session's Attach joins the client to the host agent's stream. The session's
// row, the redemption statement, the checks after it and the attach are front_native.go's (RedeemNative, NativeSession); this
// file is the token's text, the arming, and the tell-apart and audit of tokens that matched no session.
//
// The types mirror the gateway's (server/internal/rdgw: Broker, Session, Denied). The edge wiring adapts them, because the relay
// must not import the gateway package.

import (
	"context"
	"errors"
	"net/netip"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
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
			on := hvaccess.NativeDefaultRdgwEnabled
			if _, err := s.readSetting(ctx, tx, SettingRdgwEnabled, &on); err != nil || !on {
				return err
			}
			a.enabled = true
			rows, err := tx.Query(ctx, `SELECT coalesce(r.download_address, ''), coalesce(o.native_same_address, false), coalesce(o.native_enabled, true)
				FROM hyperv_relay_sessions r LEFT JOIN rdp_org_settings o ON o.organization_id = r.organization_id
				WHERE r.state = 'pending' AND r.front = 'native' AND r.gateway_token_hash IS NOT NULL AND r.gateway_expires_at > $1`, now)
			if err != nil {
				return err
			}
			defer rows.Close()
			for rows.Next() {
				var addr string
				var same, orgOn bool
				if err := rows.Scan(&addr, &same, &orgOn); err != nil {
					return err
				}
				if !orgOn {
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

// GatewaySession is a redeemed token: one session the gateway may take through tunnel auth and channel create.
type GatewaySession struct {
	s  *Service
	ns *NativeSession
}

// Redeem spends a token (at tunnel auth, with the client's own name for itself) and returns the session, or a *NativeDenied with
// a code of hvaccess.GatewayDenials. A malformed token costs no database work; an unknown one is one aggregated audit row per
// client key per 10 minutes; a token that matched a session and was refused is audited with it (rdgw.tunnel_denied) by the
// relay. The token is never in an audit row, a log or an error.
func (s *Service) Redeem(ctx context.Context, token string, addr netip.Addr, clientName string) (*GatewaySession, error) {
	if !validToken(token) {
		return nil, &NativeDenied{Reason: "malformed"}
	}
	on := hvaccess.NativeDefaultRdgwEnabled
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error { _, err := s.readSetting(ctx, tx, SettingRdgwEnabled, &on); return err }); err != nil {
		return nil, err
	}
	if !on {
		return nil, &NativeDenied{Reason: "feature_off"}
	}
	hash := hashText(token)
	ns, err := s.RedeemNative(ctx, hash, addr, cleanClientText(clientName, hvaccess.NativeLimitClientNameMax))
	var d *NativeDenied
	switch {
	case err == nil:
		s.rememberUsed(hash, ns.ID())
		return &GatewaySession{s: s, ns: ns}, nil
	case errors.As(err, &d) && d.Reason == "unknown":
		return nil, s.unmatched(ctx, hash, KeyFor(addr))
	}
	return nil, err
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

// unmatched is the answer for a token the relay found no pending session for: used (a second tunnel with the same token, or a
// token after its session ended), or unknown. A used one is audited with its session; unknown ones are one aggregated row per
// client key per 10 minutes.
func (s *Service) unmatched(ctx context.Context, hash []byte, key AddrKey) error {
	var k [32]byte
	copy(k[:], hash)
	s.native.mu.Lock()
	u, wasUsed := s.native.used[k]
	s.native.mu.Unlock()
	if wasUsed && s.now().Before(u.until) {
		s.auditUsed(ctx, u.session, key)
		return &NativeDenied{Reason: "used"}
	}
	s.unknownToken(ctx, key)
	return &NativeDenied{Reason: "unknown"}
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

// auditUsed writes rdgw.tunnel_denied for a spent token used again: the session is open or closed already and is left as it is.
func (s *Service) auditUsed(ctx context.Context, id uuid.UUID, key AddrKey) {
	var org, site, device, operator uuid.UUID
	var kind string
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id, device_id, operator_id, kind FROM hyperv_relay_sessions WHERE id = $1`, id).Scan(&org, &site, &device, &operator, &kind)
	})
	if err != nil {
		return
	}
	err = s.audit.Record(ctx, audit.Event{Actor: audit.Actor{Type: audit.ActorUser, ID: operator}, Action: hvaccess.AuditRdgwTunnelDenied, OrganizationID: org, SiteID: site,
		DeviceID: device, TargetType: "hyperv_relay_session", TargetID: id.String(), Outcome: audit.Denied,
		Details: map[string]any{"sessionId": id.String(), "kind": kind, "front": hvaccess.FrontNative, "reason": "used", "client": string(key)}})
	if err != nil {
		s.log.Warn("hyperv relay: a gateway row could not be audited", "error", err)
	}
}

// ID is the session's ID.
func (g *GatewaySession) ID() uuid.UUID { return g.ns.ID() }

// Kind is the session's kind (a console, a guest or a device).
func (g *GatewaySession) Kind() string { return g.ns.l.sess.Kind }

// Auth answers tunnel auth: the redirection flags and the idle timeout. A console redirects nothing; the others turn drives,
// printers, ports and PnP off, and the clipboard follows the organization's setting. The client enforces them.
func (g *GatewaySession) Auth(ctx context.Context) (redirFlags uint32, idleTimeoutMinutes uint32, err error) {
	flags := hvaccess.RedirDisableDrive | hvaccess.RedirDisablePrinter | hvaccess.RedirDisablePort | hvaccess.RedirDisablePnp
	clip := false
	if g.ns.l.sess.Kind != hvaccess.KindConsole {
		if clip, err = g.s.GuestClipboard(ctx, g.ns.Organization()); err != nil {
			return 0, 0, err
		}
	}
	if !clip {
		flags |= hvaccess.RedirDisableClipboard
	}
	return flags, uint32(hvaccess.NativeLimitIdleTimeoutMinutes), nil //nolint:gosec // a small constant
}

// Attach runs at channel create: it joins the client to the host agent's stream (NativeSession.Attach).
func (g *GatewaySession) Attach(ctx context.Context, requestedName string, requestedPort uint16) (Conn, error) {
	return g.ns.Attach(ctx, requestedName, requestedPort)
}

// Close ends the session with a close reason of the contract and writes the audit row. Safe to call twice.
func (g *GatewaySession) Close(reason string, _, _ int64) { g.ns.Close(reason) }

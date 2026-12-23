// Package agents enrolls EasyRMM agents with deployment tokens and serves
// their signed requests: heartbeats and the MeshAgent install (ADR-0015).
package agents

import (
	"context"
	"errors"
	"log/slog"
	"strings"
	"sync/atomic"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/meshcentral"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
)

// HeartbeatInterval is how often agents report.
const HeartbeatInterval = 60 * time.Second

// MeshAgents is the remote-access side of enrollment: where a site's
// MeshAgent comes from. It is nil when remote access is disabled.
type MeshAgents interface {
	// Group returns the MeshCentral device group of a site, or "" when the
	// site has none yet.
	Group(ctx context.Context, siteID uuid.UUID) (string, error)
	// Binary opens the MeshAgent for a MeshCentral architecture number.
	Binary(ctx context.Context, arch int) (*meshcentral.Download, error)
	// Settings returns the settings that join a device group.
	Settings(ctx context.Context, meshID string) ([]byte, error)
	// Linked is told when a device's MeshAgent link changes, so devices
	// are refreshed from MeshCentral soon.
	Linked()
}

// Service enrolls agents and serves their requests.
type Service struct {
	db    *database.DB
	audit *audit.Logger
	mesh  MeshAgents
	// meshHosts: each site's MeshCentral host, as the settings it gets name it.
	meshHosts meshHosts
	log       *slog.Logger
	now       func() time.Time
	// enroll limits new devices per address, lookups every enrollment
	// request per address, polls a waiting device's requests per key.
	enroll, lookups, polls *auth.KeyedLimiter
	waits                  *waitHub
	approvalWait           time.Duration
	// keys picks the job key that signs for each device and records what is
	// signed (ADR-0057); nil signs nothing. It signs updates (ADR-0027),
	// uninstall instructions (ADR-0050) and MeshAgent's downloads, and hears
	// what each device's heartbeat says it trusts.
	keys jobkeys.Source
	// Agent updates (ADR-0027); nil without builds.
	builds *Builds
	// stable is what organizations outside the dev scope are offered
	// (SetStable).
	stable *Builds
	// tokens seals the secrets of new deployment and approval tokens, so
	// they can be shown again (ADR-0047); nil keeps only their hashes.
	tokens *secrets.Sealer
	// removed is called once a device was deleted (ADR-0050); nil for none.
	removed func()
	// tokenEnrolled is told, in the enrollment's transaction, which token a computer enrolled with (install_token.go); nil for none.
	tokenEnrolled TokenEnrolled
	// gone is called with a device's id once it was deleted.
	gone func(uuid.UUID)
	// deviceEvent is called after a device was added or removed, or came
	// back online (ADR-0093); nil for none.
	deviceEvent func(kind string, org, device uuid.UUID)
	// wake is called when something a heartbeat answer carries became due
	// for a device (OnWake).
	wake func(id uuid.UUID, reason string)
	// help says what a Windows agent's trays offer of Get help (SetHelp).
	help func(ctx context.Context, device uuid.UUID) *agentproto.HelpPolicy
	// desktops counts a device's open remote desktop sessions by its
	// MeshCentral node ID (SetDesktopSessions); nil counts none.
	desktops func(node string) int
	// rdp counts a device's open Remote Desktop app sessions and names the
	// operator of one of them (SetRDPSessions); nil counts none.
	rdp func(device uuid.UUID) (int, uuid.UUID)
	// tamper gives Windows devices their organization's tamper protection (SetTamperPolicies, ADR-0116); nil gives none.
	tamper TamperPolicies
	// meshBins keeps the MeshAgent binaries fetched from MeshCentral.
	meshBins meshCache
	// scope decides where the agent may manage Defender exclusions and
	// report installed-file hashes (ADR-0070); nil allows every device.
	scope DefenderScope
	// version is called with an agent version the first heartbeat reports
	// for a device (ADR-0070); nil for none.
	version func(version string)
	// builtChanged is called after the served builds were loaded.
	builtChanged func()
	// roles stores what a heartbeat reports of the device's Windows roles
	// (ADR-0073); nil ignores them.
	roles RoleStore
	// dlog stores the Defender events an agent sends (ADR-0074); nil
	// ignores them.
	dlog DefenderLog
	// returned is called after a heartbeat from an agent that was away (SetOnReturn); nil for none.
	returned func(ctx context.Context, device uuid.UUID)
	// notices raises the platform notice for an address confirmation that does
	// not verify (ADR-0061); nil raises none.
	notices MoveNotices
	// meshServer is MeshCentral's agent address, wss://name:port/agent.ashx,
	// named in heartbeat answers (SetMeshServer, ADR-0061); "" names none.
	meshServer atomic.Pointer[string]
}

// RoleStore keeps the roles an agent reported (modules.Service). It runs in
// the heartbeat's transaction and says whether the agent is to rescan.
type RoleStore interface {
	StoreRoles(ctx context.Context, tx pgx.Tx, deviceID, orgID uuid.UUID, reported []agentproto.Role) (rescan bool, err error)
}

// SetOnReturn has f called with a device's id after a heartbeat from its agent when the heartbeat before it was long
// ago (the agent was stopped or the computer was off), such as to have a change that came due meanwhile read at once.
func (s *Service) SetOnReturn(f func(ctx context.Context, device uuid.UUID)) { s.returned = f }

// SetRoleStore has heartbeats' roles stored in rs (ADR-0073).
func (s *Service) SetRoleStore(rs RoleStore) { s.roles = rs }

// OnRemoved has f called after a device is deleted, such as to have the
// patching engine told at once to remove the device's EasyPatch agent.
func (s *Service) OnRemoved(f func()) { s.removed = f }

// OnDeviceGone has f called with a device's id once it was deleted, such as
// to close its agent channel connection (ADR-0059).
func (s *Service) OnDeviceGone(f func(uuid.UUID)) { s.gone = f }

// OnDeviceEvent has f called after a device is added or removed, or its
// agent checks in again after being announced offline, such as to start the
// workflows listening for it (ADR-0093). kind is "device_added",
// "device_removed" or "device_online". f must not block.
func (s *Service) OnDeviceEvent(f func(kind string, org, device uuid.UUID)) { s.deviceEvent = f }

func (s *Service) emit(kind string, org, device uuid.UUID) {
	if s.deviceEvent != nil {
		s.deviceEvent(kind, org, device)
	}
}

// SetHelp has the heartbeat answer of a Windows agent say what its trays
// offer of Get help (ADR-0121).
func (s *Service) SetHelp(f func(ctx context.Context, device uuid.UUID) *agentproto.HelpPolicy) {
	s.help = f
}

// OnWake has f called when something the heartbeat answer carries became due
// for a device, such as its removal, so that its agent can check in at once
// (ADR-0059). The heartbeat carries it anyway.
func (s *Service) OnWake(f func(id uuid.UUID, reason string)) { s.wake = f }

// SetSealer keeps new tokens' secrets, sealed with sl, so that their install
// commands can be shown again (ADR-0047).
func (s *Service) SetSealer(sl *secrets.Sealer) { s.tokens = sl }

// New returns a Service. mesh may be nil.
func New(db *database.DB, auditLog *audit.Logger, mesh MeshAgents, log *slog.Logger) *Service {
	return &Service{
		db: db, audit: auditLog, mesh: mesh, log: log, now: time.Now,
		// A whole office may enroll at once from one address; the limit
		// only keeps junk from loading the database. Tokens cannot be
		// guessed.
		enroll: auth.NewKeyedLimiter(250*time.Millisecond, 120, 10_000),
		// Devices waiting for approval ask again every ApprovalWait or so,
		// possibly thousands behind one address.
		lookups:      auth.NewKeyedLimiter(20*time.Millisecond, 1000, 10_000),
		polls:        auth.NewKeyedLimiter(2*time.Second, 5, MaxWaiting),
		waits:        newWaitHub(),
		approvalWait: agentproto.ApprovalWait,
	}
}

// SetKeys gives the service the job keys (ADR-0057): enrollment and heartbeat
// answers carry the key each device is signed for, for agents to pin
// (ADR-0017), and instructions are signed with it.
func (s *Service) SetKeys(keys jobkeys.Source) { s.keys = keys }

// Errors the agent API maps to responses.
var (
	// ErrTokenInvalid covers unknown, expired, revoked and used-up tokens
	// alike, so a caller learns nothing about tokens it does not hold.
	ErrTokenInvalid = errors.New("agents: deployment token not valid")
	// ErrKeyInUse means another device already enrolled with this key.
	ErrKeyInUse = errors.New("agents: public key already enrolled")
	// ErrUnauthorized is a signature that does not verify.
	ErrUnauthorized = errors.New("agents: request not authenticated")
	// ErrClockSkew is a request timestamp too far from the server's clock.
	ErrClockSkew = errors.New("agents: request time outside the allowed skew")
	// ErrReplay is a nonce seen before.
	ErrReplay = errors.New("agents: request replayed")
	// ErrUnknownDevice is a device that does not exist (any more).
	ErrUnknownDevice = errors.New("agents: unknown device")
	// ErrRateLimited is too many enrollments from one address.
	ErrRateLimited = errors.New("agents: too many enrollments")
	// ErrMeshUnavailable means MeshAgent cannot be delivered now.
	ErrMeshUnavailable = errors.New("agents: MeshAgent is not available")
)

// NonceInterval is how often Run removes nonces that can no longer be
// replayed. Every signed request stores one for six minutes (MaxSkew and a
// minute's grace), so removing them each minute keeps the table at about seven
// minutes of requests. Removed hourly, an hour of 2000 agents left 63 MB of
// nonces and one large delete (docs/development/drills.md).
const NonceInterval = time.Minute

// Run removes expired nonces every NonceInterval until ctx ends.
func (s *Service) Run(ctx context.Context) {
	tick := time.NewTicker(NonceInterval)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
		}
		if err := s.PruneNonces(ctx); err != nil && ctx.Err() == nil {
			s.log.Error("agents: removing expired nonces failed", "error", err)
		}
	}
}

// PruneNonces removes nonces that can no longer be replayed.
func (s *Service) PruneNonces(ctx context.Context) error {
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `DELETE FROM agent_nonces WHERE expires_at < now()`); err != nil {
			return err
		}
		_, err := tx.Exec(ctx, `DELETE FROM retired_agent_nonces WHERE expires_at < now()`)
		return err
	})
}

// Cleanup removes expired nonces, enrollment requests nobody needs any
// more, removed devices no longer waited for (ADR-0050), and agent
// updates stuck in "sent" past UpdateTimeout (the agent never came back).
func (s *Service) Cleanup(ctx context.Context) error {
	if err := s.PruneNonces(ctx); err != nil {
		return err
	}
	return s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := cleanupRequests(ctx, tx); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM retired_devices WHERE expires_at < now()`); err != nil {
			return err
		}
		_, err := tx.Exec(ctx,
			`UPDATE agent_updates SET state = 'failed', attempts = attempts + 1,
				error = 'The agent did not come back with the new build.',
				updated_at = now()
			 WHERE state = 'sent' AND sent_at < now() - $1::interval`,
			UpdateTimeout)
		return err
	})
}

// facts are validated, cleaned device facts.
type facts struct {
	hostname, os, platform, arch, version string
	meshNode                              string            // MeshCentral encoding, "" if none
	sha256                                string            // the agent's executable, "" if not reported
	meshSettings                          string            // the MeshAgent settings the agent applied, "" if not reported
	role                                  string            // server or workstation, "" if not reported (ADR-0053)
	roles                                 []agentproto.Role // the roles the agent detected, nil if not reported (ADR-0073)
}

// cleanFacts validates what an agent reports. Free text is cut to the
// column sizes and stripped of control characters rather than refused, so
// an odd OS name never stops a device from enrolling.
func cleanFacts(f agentproto.Facts) (facts, error) {
	out := facts{
		hostname: clean(f.Hostname, 255),
		os:       clean(f.OS, 500),
		arch:     clean(f.Arch, 32),
		version:  clean(f.AgentVersion, 64),
	}
	if out.hostname == "" {
		return facts{}, errors.New("hostname is required")
	}
	switch f.Platform {
	case "windows", "linux", "macos":
		out.platform = f.Platform
	default:
		out.platform = "other"
	}
	if agentproto.ValidSHA256(f.AgentSHA256) {
		out.sha256 = f.AgentSHA256
	}
	out.roles = f.Roles
	if f.Role == "server" || f.Role == "workstation" {
		out.role = f.Role
	}
	if agentproto.ValidSHA256(f.MeshSettingsSHA256) {
		out.meshSettings = f.MeshSettingsSHA256
	}
	if f.MeshNodeID != "" {
		key, err := agentproto.MeshNodeKey(f.MeshNodeID)
		if err != nil {
			return facts{}, err
		}
		out.meshNode = key
	}
	return out, nil
}

func clean(s string, maxRunes int) string {
	s = strings.ToValidUTF8(s, "")
	s = strings.Map(func(r rune) rune {
		if unicode.IsControl(r) {
			return -1
		}
		return r
	}, s)
	s = strings.TrimSpace(s)
	if utf8.RuneCountInString(s) > maxRunes {
		s = string([]rune(s)[:maxRunes])
	}
	return s
}

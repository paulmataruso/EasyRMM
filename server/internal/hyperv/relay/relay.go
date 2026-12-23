// Package relay is the server's half of reaching a Hyper-V virtual machine (ADR-0104): the console of a VM, like Hyper-V
// Manager's, and RDP to a guest through the host. It checks who may open a session, keeps the session's row, hands the
// browser a one-time ticket, pairs the browser's stream with the host agent's outbound stream, and runs guacd between
// them so the credentials are used by the server and never reach the browser or the agent.
//
//	browser --wss--> server --Guacamole--> guacd --RDP--> server's one-shot listener --wss--> host agent --tcp--> VMMS or guest
//
// The rules it keeps:
//   - A ticket is single use, lives 30 seconds, is bound to the web session and user that asked, is stored hashed and
//     compared in constant time, and is never logged. The agent's token is the same, 20 seconds, in a header.
//   - A typed credential is a hvaccess.Secret: held in memory until guacd's handshake ends (at most 20 seconds), zeroed,
//     and never in a row, a job, a log or an audit record.
//   - What the browser may send guacd is the contract's allow-list; anything else closes the session.
//   - A VM or linked guest the caller has no standing on is not found (404), for both kinds of session.
//   - Every end of a session writes its row and one audit record; nothing a guest writes decides anything here.
package relay

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net"
	"net/netip"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rdgw"
	"github.com/paulmataruso/easyrmm/server/internal/rdpcreds"
)

// Jobs starts the host's relay jobs. The wiring adapts jobs.Service.RunWinmod; the caller is the operator for an open
// (so the job's permission, step-up and audit are the operator's own) and the system for housekeeping.
type Jobs interface {
	Start(ctx context.Context, c access.Caller, device uuid.UUID, action string, params json.RawMessage) error
}

// Creds opens a saved credential for a Hyper-V session (rdpcreds.Service.OpenForHyperv).
type Creds interface {
	OpenForHyperv(ctx context.Context, u rdpcreds.HypervUse) (*rdpcreds.Opened, error)
}

// Guests says which device, if any, a VM is linked to (the host's guest links, WP-G). A VM that is not linked has no
// guest device: the host's site rights are then the only check.
type Guests interface {
	LinkedGuest(ctx context.Context, host uuid.UUID, vmID string) (guest uuid.UUID, linked bool, err error)
}

// Guacd says where guacd is and how the server meets it.
type Guacd struct {
	// Addr is guacd's control address (host:port) on the isolated bridge network.
	Addr string
	// Gateway is the address the server listens on for guacd's RDP connection: the bridge network's gateway address.
	Gateway netip.Addr
	// Peer is guacd's own address on that network; only it may connect to the one-shot listener.
	Peer netip.Addr
	// Dial connects to guacd; nil dials Addr over TCP. A test replaces it.
	Dial func(ctx context.Context) (net.Conn, error)
}

// Config is what the service is built with.
type Config struct {
	Guacd Guacd
	// Caller builds a person's rights again (the wiring adapts auth.Service.LoadPrincipal). The relay reads them every five
	// minutes for the life of a session and ends it with rights_removed when they no longer cover it. Required.
	Caller func(ctx context.Context, user uuid.UUID) (access.Caller, error)
}

// Service runs the sessions.
type Service struct {
	db     *database.DB
	audit  *audit.Logger
	jobs   Jobs
	creds  Creds
	guests Guests
	cfg    Config
	log    *slog.Logger
	now    func() time.Time

	// native is the download's and the broker's state (native.go).
	native nativeState

	// nativeClosed is told when a native session's row closes, so what the download made for it (a console's temporary account)
	// can be removed. Set once, before the service runs.
	nativeClosed func(ctx context.Context, sess Session, reason string)

	// rdpChanged is told when a device's count of attached Remote Desktop app sessions changed (deviceRDPSessions).
	rdpChanged func(device uuid.UUID)

	mu       sync.Mutex
	live     map[uuid.UUID]*live
	stopping bool
	wg       sync.WaitGroup
}

// New builds the service. Every dependency but the saved credentials (remote access, which the native front end does not need) is required: a service without the linked-guest lookup would skip the second
// permission check, so New refuses it.
func New(db *database.DB, auditLog *audit.Logger, jobs Jobs, creds Creds, guests Guests, cfg Config, log *slog.Logger) (*Service, error) {
	switch {
	case db == nil || auditLog == nil || jobs == nil || guests == nil || cfg.Caller == nil:
		return nil, errors.New("relay: a dependency is missing")
	case log == nil:
		log = slog.Default()
	}
	s := &Service{db: db, audit: auditLog, jobs: jobs, creds: creds, guests: guests, cfg: cfg, log: log, now: time.Now, live: map[uuid.UUID]*live{}}
	// A spent token is remembered for as long as a token can live, so a second use is told from an unknown token.
	s.native.tickets = rdgw.NewTickets[ticketData](rdgw.ReconnectPolicy{Remember: (hvaccess.NativeLimitTokenSecondsMax + 60) * time.Second}, func() time.Time { return s.now() })
	return s, nil
}

// Available says guacd is configured. Without it every open answers that the console is not available on this server.
func (s *Service) Available() bool { return s.cfg.Guacd.Addr != "" && s.cfg.Guacd.Gateway.IsValid() }

// Session is one session as the API serves it. It holds no secret.
type Session struct {
	ID             uuid.UUID `json:"id"`
	OrganizationID uuid.UUID `json:"organizationId"`
	SiteID         uuid.UUID `json:"siteId"`
	DeviceID       uuid.UUID `json:"deviceId"`
	VMID           string    `json:"vmId"`
	VMName         string    `json:"vmName"`
	Kind           string    `json:"kind"`
	State          string    `json:"state"`
	OperatorID     uuid.UUID `json:"operatorId"`
	Operator       string    `json:"operator"`
	CredentialMode string    `json:"credentialMode"`
	// Front is "browser" (guacd) or "native" (the Remote Desktop app through the gateway).
	Front string `json:"front"`
	// ClientAddress is where a native session's Remote Desktop app connected from, once it has; AddressMismatch says that was
	// not the address the file was downloaded from.
	ClientAddress   *string    `json:"clientAddress"`
	AddressMismatch bool       `json:"addressMismatch"`
	GuestAddress    *string    `json:"guestAddress"`
	GuestPort       *int       `json:"guestPort"`
	CreatedAt       time.Time  `json:"createdAt"`
	OpenedAt        *time.Time `json:"openedAt"`
	ClosedAt        *time.Time `json:"closedAt"`
	CloseReason     *string    `json:"closeReason"`
	// EndsAt is when an open session reaches its longest allowed time; only the list sets it, and only for a session that is not closed.
	EndsAt   *time.Time `json:"endsAt,omitempty"`
	BytesIn  *int64     `json:"bytesIn"`
	BytesOut *int64     `json:"bytesOut"`
	// Mine says the caller opened it, which is who may end it without hyperv.manage.
	Mine bool `json:"mine"`
}

// CredentialInput is the account an open uses: a saved credential, or a typed one. The password is a Secret: decoded
// from the request's JSON straight into bytes, and zeroed once the session's handshake has used it.
type CredentialInput struct {
	SavedID  *uuid.UUID      `json:"savedId"`
	Domain   string          `json:"domain"`
	Username string          `json:"username"`
	Password hvaccess.Secret `json:"password"`
	// Temporary asks for a temporary account made by the host's agent for this one session (console only): no account is typed,
	// saved or sent.
	Temporary bool `json:"temporary"`
	// Auto asks the server to choose the account (one click): the saved account that resolves for the computer (rdpcreds
	// Resolve, the lowest level first), else for a console a temporary account, else the refusal credential_needed, which
	// the viewer's window answers with one user name and password prompt. NoTemporary skips the temporary account, for a
	// host that has already refused one.
	Auto        bool `json:"auto"`
	NoTemporary bool `json:"noTemporary"`
}

// Resolver chooses the saved account an automatic open uses (rdpcreds.Service.Resolve). A Creds that is not a Resolver
// leaves an automatic open with the temporary account or the prompt.
type Resolver interface {
	Resolve(ctx context.Context, c access.Caller, deviceID uuid.UUID, purpose string) ([]rdpcreds.Candidate, error)
}

// OpenInput is a request to open a session. The host and the VM come from the path, the web session from the request.
type OpenInput struct {
	Host uuid.UUID `json:"-"`
	VMID string    `json:"-"`
	// WebSession is the request's own session; the ticket is bound to it.
	WebSession uuid.UUID `json:"-"`
	// Front is "browser" (the default) or "native": the file for the operator's own Remote Desktop app (ADR-0107).
	Front string `json:"front"`
	Kind  string `json:"kind"`
	// Address and Port name the guest for a guest_rdp session; a console has neither.
	Address string `json:"address"`
	Port    int    `json:"port"`
	// Confirm is "port:<n>" for a port other than 3389.
	Confirm    string          `json:"confirm"`
	Credential CredentialInput `json:"credential"`
	Size       Size            `json:"size"`
	DPI        int             `json:"dpi"`
	// Basic asks a console for the basic session even when the host offers the enhanced one (the viewer's way to fall back
	// when the guest cannot do the enhanced one). Without it the server chooses the enhanced session when the host's setting is on.
	Basic bool `json:"basic,omitempty"`
}

// Size is the display's size in pixels.
type Size struct {
	Width  int `json:"width"`
	Height int `json:"height"`
}

// OpenResult is what an open answers: the session, where its stream is, and the one-time ticket.
type OpenResult struct {
	SessionID  uuid.UUID `json:"sessionId"`
	StreamPath string    `json:"streamPath"`
	Ticket     string    `json:"ticket"`
	ExpiresAt  time.Time `json:"expiresAt"`
	// TakesOver names the operators whose open console on this VM the new one will disconnect: a second console takes
	// over the first (the spike). It is empty for a guest RDP session and when nobody else has the console.
	TakesOver []string `json:"takesOver"`
	// HardEndsAt is when the session reaches its longest allowed time (the viewer warns two minutes before), and IdleMinutes
	// how long without input ends it.
	HardEndsAt  time.Time `json:"endsAt"`
	IdleMinutes int       `json:"idleMinutes"`
	// Mode is "enhanced" or "basic" for a console (the viewer says which); "" for any other session.
	Mode string `json:"mode,omitempty"`
}

// StreamPath is the browser stream of a session.
func StreamPath(id uuid.UUID) string {
	return strings.Replace(hvaccess.APIStreamPath, "{id}", id.String(), 1)
}

// Refusal is a refusal code of the contract as a conflict, with the contract's sentence.
func Refusal(code string) error {
	if msg, ok := hvaccess.Refusals[code]; ok {
		return refusalErr(code, msg)
	}
	return refusalErr(code, "The session could not be opened.")
}

// Shutdown closes every session for a stopping server and waits for them to end.
func (s *Service) Shutdown(ctx context.Context) {
	s.mu.Lock()
	s.stopping = true
	all := make([]*live, 0, len(s.live))
	for _, l := range s.live {
		all = append(all, l)
	}
	s.mu.Unlock()
	for _, l := range all {
		s.end(l, hvaccess.CloseServerStopping)
	}
	done := make(chan struct{})
	go func() { s.wg.Wait(); close(done) }()
	select {
	case <-done:
	case <-ctx.Done():
	}
}

// OnNativeClosed registers a function called after a native session's row closed, whatever the reason (an unused file's
// pending row included), with the session as it was. The server uses it to remove the temporary account a download made for a
// console. Call it once, before the service runs.
func (s *Service) OnNativeClosed(f func(ctx context.Context, sess Session, reason string)) {
	s.nativeClosed = f
}

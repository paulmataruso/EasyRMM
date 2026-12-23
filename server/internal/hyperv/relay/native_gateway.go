package relay

// The edge wiring of the broker (ADR-0107, "The interfaces"): the gateway's Broker, Session and Observer made of this package's
// arming, redemption and audit. The gateway package (server/internal/rdgw) has no database and does not know this package; this
// file is the one place that knows both.

import (
	"context"
	"log/slog"
	"net/http"
	"net/netip"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/rdgw"
)

// GatewayOptions are what the server gives NewGateway beyond the broker.
type GatewayOptions struct {
	// ClientAddr is the client's address as the server's real-IP handling sees it; nil takes the connection's address.
	ClientAddr func(*http.Request) netip.Addr
	// Saturated is told when the gateway's pre-authentication cap was hit three times in ten minutes (a server health notice).
	Saturated func()
	Logger    *slog.Logger
	// Limits and Timing override the contract's values; the zero value is production's. Tests set them.
	Limits rdgw.Limits
	Timing rdgw.Config
}

// NewGateway builds the Remote Desktop app's gateway on this service. The gateway counts the failed redemptions of a client key
// and decides its lockout; this service writes the audit rows. Unknown tokens are audited by Redeem (one aggregated row per key per
// 10 minutes), so the gateway's own report of them is not wired a second time.
func (s *Service) NewGateway(o GatewayOptions) *rdgw.Gateway {
	cfg := o.Timing
	cfg.Broker = gatewayBroker{s}
	cfg.Observer = gatewayObserver{s: s, saturated: o.Saturated, failed: o.Limits.FailedPerKey}
	cfg.Limits = o.Limits
	cfg.Logger = o.Logger
	cfg.ClientAddr = o.ClientAddr
	cfg.Now = s.now
	return rdgw.New(cfg)
}

type gatewayBroker struct{ s *Service }

func (b gatewayBroker) Armed(key rdgw.AddrKey) bool { return b.s.Armed(AddrKey(key)) }

func (b gatewayBroker) Redeem(ctx context.Context, token string, addr netip.Addr, clientName string) (rdgw.Session, error) {
	g, err := b.s.Redeem(ctx, token, addr, clientName)
	if err != nil {
		return nil, denied(err)
	}
	return gatewaySession{g}, nil
}

// denied turns the service's refusal into the gateway's; any other error stays one (the gateway answers it as an internal error).
func denied(err error) error {
	if d, ok := err.(*NativeDenied); ok { //nolint:errorlint // Redeem and Attach return the refusal itself, never wrapped
		return &rdgw.Denied{Reason: d.Reason}
	}
	return err
}

type gatewaySession struct{ g *GatewaySession }

func (s gatewaySession) ID() uuid.UUID { return s.g.ID() }

func (s gatewaySession) Kind() string { return s.g.Kind() }

func (s gatewaySession) Auth(ctx context.Context) (uint32, uint32, error) {
	flags, idle, err := s.g.Auth(ctx)
	return flags, idle, denied(err)
}

func (s gatewaySession) Watch(alive func(context.Context) bool) { s.g.ns.Watch(alive) }

func (s gatewaySession) Attach(ctx context.Context, name string, port uint16) (rdgw.Conn, error) {
	c, err := s.g.Attach(ctx, name, port)
	if err != nil {
		return nil, denied(err)
	}
	return c, nil
}

func (s gatewaySession) Close(reason string, in, out int64) { s.g.Close(reason, in, out) }

// gatewayObserver carries the gateway's own refusals to the audit and the health page. Denied (the gateway's malformed and protocol
// refusals) is counted by the gateway itself; UnknownTokens is the broker's, so it is not written a second time.
type gatewayObserver struct {
	s         *Service
	saturated func()
	failed    int
}

func (gatewayObserver) Denied(rdgw.AddrKey, string)     {}
func (gatewayObserver) UnknownTokens(rdgw.AddrKey, int) {}

func (o gatewayObserver) Lockout(key rdgw.AddrKey) {
	n := o.failed
	if n <= 0 {
		n = hvaccess.NativeLimitFailedRedemptionsPerKey
	}
	o.s.AuditLockout(context.Background(), AddrKey(key), n)
}

func (o gatewayObserver) Saturated() {
	if o.saturated != nil {
		o.saturated()
	}
}

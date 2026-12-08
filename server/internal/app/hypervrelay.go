package app

import (
	"context"
	"encoding/json"
	"log/slog"
	"net"
	"net/netip"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/config"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/relay"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
)

// relayJobs starts the host's relay jobs through the Hyper-V module's actions (ADR-0104). It is not an automatic read:
// the operator's own permission, step-up and audit apply.
type relayJobs struct{ jobs *jobs.Service }

func (r relayJobs) Start(ctx context.Context, c access.Caller, device uuid.UUID, action string, params json.RawMessage) error {
	// The device RDP actions name their module ("remote.rdp_relay_open"); the Hyper-V ones are bare ("relay_open").
	if !strings.Contains(action, ".") {
		action = "hyperv." + action
	}
	_, err := r.jobs.RunWinmod(ctx, c, jobs.WinmodInput{DeviceID: device, Action: action, Params: params})
	return err
}

// buildHypervRelay builds the console relay. Without guacd's addresses it is still built (the routes answer that consoles
// are not available) so the rest of the console does not depend on it.
func buildHypervRelay(cfg *config.Config, d *Deps, db *database.DB, log *slog.Logger) error {
	g := relay.Guacd{Gateway: cfg.GuacdGateway, Peer: cfg.GuacdAddress}
	if cfg.GuacdAddress.IsValid() {
		g.Addr = net.JoinHostPort(cfg.GuacdAddress.String(), "4822")
	}
	// Saved credentials come with remote access; the native front end needs none, so the relay is built without them.
	var creds relay.Creds
	if d.RDPCreds != nil {
		creds = d.RDPCreds
	}
	svc, err := relay.New(db, d.Audit, relayJobs{d.Jobs}, creds, relay.SQLGuests{DB: db}, relay.Config{Guacd: g}, log)
	if err != nil {
		return err
	}
	d.HyperVRelay = svc
	d.Jobs.OnWinmodResult(relayOpenHook(svc))
	// A host that moves to another organization takes nobody's open console or remote desktop session with it (ADR-0104).
	d.Devices.OnLeftOrganization(svc.EndForDevices)
	return nil
}

// nativeGateway names the server for a Remote Desktop app file: the primary console name, or the refusal when there is none or it
// is an address (the client needs a certificate for a name).
func nativeGateway(primary func() string) func(context.Context) (string, string) {
	return func(context.Context) (string, string) {
		name := primary()
		if name == "" {
			return "", "gateway_name_missing"
		}
		if _, err := netip.ParseAddr(strings.Trim(name, "[]")); err == nil {
			return "", "ip_only"
		}
		return name, ""
	}
}

// openResulter is the part of the relay the host's answer to relay_open goes to.
type openResulter interface {
	RelayOpenResult(ctx context.Context, session uuid.UUID, ok bool, code string)
}

// relayOpenHook reads the result of a relay_open job: a refusal or failure ends the pending session with its reason (the
// agent never attached), and a success changes nothing (the agent's stream does). The session ID comes from the job's
// own parameters. The session is ended outside the result's transaction.
func relayOpenHook(svc openResulter) jobs.WinmodResultHook {
	return func(ctx context.Context, _ pgx.Tx, ev jobs.WinmodResultEvent) error {
		if ev.Action.Module != modules.HyperV && ev.Action.Module != modules.Remote || !strings.HasSuffix(ev.Action.Name, "relay_open") {
			return nil
		}
		var p struct {
			SessionID uuid.UUID `json:"sessionId"`
		}
		if json.Unmarshal(ev.Params, &p) != nil || p.SessionID == uuid.Nil || ev.Result == nil {
			return nil //nolint:nilerr // parameters the hook cannot read belong to no session; the job itself is unaffected
		}
		code, ok := "", ev.Result.OK
		if ev.Result.Error != nil {
			code = ev.Result.Error.Code
		} else if ok {
			var r struct {
				Ok   bool   `json:"ok"`
				Code string `json:"code"`
			}
			if json.Unmarshal(ev.Result.Data, &r) == nil {
				ok, code = r.Ok, r.Code
			}
		}
		go svc.RelayOpenResult(context.WithoutCancel(ctx), p.SessionID, ok, code)
		return nil
	}
}

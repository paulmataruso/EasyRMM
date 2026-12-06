package app

import (
	"context"
	"encoding/json"
	"log/slog"
	"net"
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
	_, err := r.jobs.RunWinmod(ctx, c, jobs.WinmodInput{DeviceID: device, Action: "hyperv." + action, Params: params})
	return err
}

// buildHypervRelay builds the console relay. Without guacd's addresses it is still built (the routes answer that consoles
// are not available) so the rest of the console does not depend on it.
func buildHypervRelay(cfg *config.Config, d *Deps, db *database.DB, log *slog.Logger) error {
	g := relay.Guacd{Gateway: cfg.GuacdGateway, Peer: cfg.GuacdAddress}
	if cfg.GuacdAddress.IsValid() {
		g.Addr = net.JoinHostPort(cfg.GuacdAddress.String(), "4822")
	}
	svc, err := relay.New(db, d.Audit, relayJobs{d.Jobs}, d.RDPCreds, relay.SQLGuests{DB: db}, relay.Config{Guacd: g}, log)
	if err != nil {
		return err
	}
	d.HyperVRelay = svc
	d.Jobs.OnWinmodResult(func(ctx context.Context, _ pgx.Tx, ev jobs.WinmodResultEvent) error {
		if ev.Action.Module != modules.HyperV || !strings.HasSuffix(ev.Action.Name, "relay_open") {
			return nil
		}
		var p struct {
			SessionID uuid.UUID `json:"sessionId"`
		}
		if json.Unmarshal(ev.Params, &p) != nil || p.SessionID == uuid.Nil || ev.Result == nil {
			return nil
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
		go d.HyperVRelay.RelayOpenResult(context.WithoutCancel(ctx), p.SessionID, ok, code) // not inside the result's transaction
		return nil
	})
	return nil
}

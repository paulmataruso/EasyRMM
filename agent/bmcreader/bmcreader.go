// Package bmcreader is the agent's side of a site's BMC reader (ADR-0098): the
// agent the operator nominated asks the server for the site's management
// controllers, reads each over Redfish with the account the server hands over
// for this one reading, and sends the readings back. A computer that is not the
// reader is told there is nothing to read and does nothing.
package bmcreader

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"time"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/agent/redfish"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// readWithin bounds one controller's reading.
const readWithin = 2 * time.Minute

// Server is what the reader needs of the server.
type Server interface {
	BMCTargets(ctx context.Context) (agentproto.BMCTargets, error)
	BMCReadings(ctx context.Context, r agentproto.BMCReadings) error
}

// Reader reads a site's controllers.
type Reader struct {
	Server Server
	Log    *slog.Logger
	// Read reads one controller; redfish.Client.Read when nil (tests replace it).
	Read func(ctx context.Context, t agentproto.BMCTarget) *agentproto.RedfishReport
}

func read(ctx context.Context, t agentproto.BMCTarget) *agentproto.RedfishReport {
	c := &redfish.Client{Base: "https://" + t.Address, Username: t.Username, Password: t.Password, Pin: t.Pin}
	return c.Read(ctx)
}

// Run asks for the targets, reads them one after the other and sends the
// readings. There is no queue: a reading that cannot be sent is dropped, and the
// next one is fresher. A server without the endpoint answers 404, which is
// dropped quietly.
func (r *Reader) Run(ctx context.Context) {
	targets, err := r.Server.BMCTargets(ctx)
	if err != nil {
		var e *client.Error
		if !errors.As(err, &e) || e.Status != http.StatusNotFound {
			r.Log.Debug("asking for the controllers to read failed", "error", err)
		}
		return
	}
	if len(targets.Targets) == 0 {
		return
	}
	rd := r.Read
	if rd == nil {
		rd = read
	}
	out := agentproto.BMCReadings{}
	for _, t := range targets.Targets {
		if ctx.Err() != nil {
			return
		}
		rctx, cancel := context.WithTimeout(ctx, readWithin)
		rep := rd(rctx, t)
		cancel()
		out.Readings = append(out.Readings, agentproto.BMCReading{ID: t.ID, Report: *rep})
	}
	// The accounts were for the readings only.
	for i := range targets.Targets {
		targets.Targets[i].Password = ""
	}
	if err := r.Server.BMCReadings(ctx, out); err != nil && ctx.Err() == nil {
		r.Log.Warn("sending the controller readings failed; they are dropped", "error", err)
	}
}

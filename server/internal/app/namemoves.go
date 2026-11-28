package app

import (
	"net/url"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/config"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentapi"
	"github.com/paulmataruso/easyrmm/server/internal/namemoves"
)

// nameMoves builds the moves of the deployment to a new name (ADR-0061,
// slice 4) and the pair .env names, the primary until the first move. The
// server serves agents on an address when it is one of its configured origins
// or a trusted added name (ADR-0055).
func nameMoves(cfg *config.Config, d *Deps, addresses []agentapi.Address) (*namemoves.Service, namemoves.Pair) {
	served := func(origin string) bool {
		want, err := agentproto.MoveTarget(origin)
		if err != nil {
			return false
		}
		for _, a := range addresses {
			if got, err := agentproto.MoveTarget(a.URL); err == nil && got == want {
				return true
			}
		}
		u, err := url.Parse(want)
		return err == nil && d.TLSAdd != nil && d.TLSAdd.Trusted(u.Hostname())
	}
	env := namemoves.Pair{Console: recordedOrigin(cfg.PublicURL)}
	if cfg.Mesh.Enabled && cfg.MeshPublicURL != nil {
		env.Mesh = recordedOrigin(cfg.MeshPublicURL)
	}
	return namemoves.New(namemoves.Deps{DB: d.DB, Audit: d.Audit, HoldDir: cfg.UpdaterStatusDir, Served: served, Env: env}), env
}

// consoleAddresses are the console addresses the server answers on, as origins.
func consoleAddresses(addresses []agentapi.Address) []string {
	var out []string
	for _, a := range addresses {
		if o, err := agentproto.MoveTarget(a.URL); err == nil {
			out = append(out, o)
		}
	}
	return out
}

package app

import (
	"context"
	"net/url"
	"slices"
	"strconv"
	"strings"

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
	return namemoves.New(namemoves.Deps{DB: d.DB, Audit: d.Audit, HoldDir: cfg.UpdaterStatusDir, Served: served, Env: env, Blockers: stepFourBlockers(d), StartBlockers: namemoves.StartBlockers(d.DB, nil)}), env
}

// stepFourBlockers is what the old console name waits for before it sends
// browsers to the new one (ADR-0061): every enabled single sign-on provider
// must have completed a sign-in at the new name, or people would be sent round
// between the two; and nobody may be left whose only second factor is a key
// that cannot be used at the new name yet.
func stepFourBlockers(d *Deps) func(ctx context.Context, to namemoves.Pair) ([]string, error) {
	return func(ctx context.Context, to namemoves.Pair) ([]string, error) {
		var out []string
		// People whose only second factor is a key under the old name: the
		// browser must be able to use it at the new one before the old name
		// stops answering (ADR-0061, slice 7).
		if people, err := d.Auth.OnlyKeysFromTheOldName(ctx, to.Console); err != nil {
			return nil, err
		} else if len(people) > 0 {
			list := strings.Join(people[:min(len(people), 5)], ", ")
			if len(people) > 5 {
				list += " and " + strconv.Itoa(len(people)-5) + " more"
			}
			out = append(out, strconv.Itoa(len(people))+" "+plural(len(people), "person has", "people have")+
				" only a security key from the old name, which has not worked at "+strings.TrimPrefix(to.Console, "https://")+" yet ("+list+")")
		}
		names, err := d.SSO.UnconfirmedAt(ctx, to.Console)
		if err != nil {
			return nil, err
		}
		for _, n := range names {
			out = append(out, "single sign-on through "+n+" has not completed a sign-in at "+strings.TrimPrefix(to.Console, "https://"))
		}
		return out, nil
	}
}

func plural(n int, one, many string) string {
	if n == 1 {
		return one
	}
	return many
}

// ssoNames are the console origins a provider's redirect URI is shown for: the
// primary name, the addresses the server answers on and every name a move used.
func ssoNames(moves *namemoves.Service, addresses []agentapi.Address) func(ctx context.Context) []string {
	return func(ctx context.Context) []string {
		var out []string
		add := func(o string) {
			if o != "" && !slices.Contains(out, o) {
				out = append(out, o)
			}
		}
		add(moves.PrimaryName())
		if list, err := moves.List(ctx); err == nil {
			for _, m := range list {
				add(m.From.Console)
				add(m.To.Console)
			}
		}
		for _, o := range consoleAddresses(addresses) {
			add(o)
		}
		return out
	}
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

package app

import (
	"context"
	"log/slog"
	"net/url"
	"slices"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/namemoves"
)

// certRetirer stops the renewal of the certificate of a name step 5 of a move
// retired (ADR-0061), unless a security key is still registered under it:
// then the name's /.well-known/webauthn needs the certificate. The name stays
// held, so a browser that comes to it still gets the answer that says where
// the console went; the certificate expires on its own.
type certRetirer struct {
	moves *namemoves.Service
	env   namemoves.Pair
	tls   interface{ SetRetired([]string) }
	keys  func(ctx context.Context, host string) (bool, error)
	log   *slog.Logger
}

// retired is the hosts to stop renewing now.
func (r *certRetirer) retired(ctx context.Context) ([]string, error) {
	list, err := r.moves.List(ctx)
	if err != nil {
		return nil, err
	}
	console, mesh := namemoves.OldNames(list, r.env)
	var out []string
	for _, o := range append(console, mesh...) {
		u, err := url.Parse(o)
		if err != nil || u.Hostname() == "" {
			continue
		}
		h := u.Hostname()
		if _, gone := r.moves.RetiredFor(h); !gone || slices.Contains(out, h) {
			continue
		}
		if r.keys != nil {
			any, err := r.keys(ctx, h)
			if err != nil {
				return nil, err
			}
			if any {
				continue
			}
		}
		out = append(out, h)
	}
	return out, nil
}

// Run applies the list until ctx ends.
func (r *certRetirer) Run(ctx context.Context) {
	t := time.NewTicker(30 * time.Second)
	defer t.Stop()
	for {
		if hosts, err := r.retired(ctx); err != nil {
			r.log.Warn("tls: reading the retired names failed", "error", err)
		} else {
			r.tls.SetRetired(hosts)
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

package app

import (
	"net"
	"net/url"
	"sync/atomic"

	"github.com/paulmataruso/easyrmm/server/internal/config"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/pki"
)

// addedOrigins is the name pair the console added (ADR-0055, 5b3; a DNS
// install adds one to move to it, ADR-0061) as origins: the router serves
// them like configured ones, state-changing requests may come from them and
// the console may frame MeshCentral under them. It changes while the server
// runs, so each user reads it at the moment of a request.
type addedOrigins struct {
	cfg *config.Config
	ca  *pki.Authority
	cur atomic.Pointer[httpapi.Origin]
}

func newAddedOrigins(cfg *config.Config, ca *pki.Authority) *addedOrigins {
	return &addedOrigins{cfg: cfg, ca: ca}
}

// Set takes the names of the added pair: console name and remote-access name,
// or none when the pair is removed.
func (a *addedOrigins) Set(names []string) {
	if len(names) != 2 {
		a.cur.Store(nil)
		return
	}
	o := httpapi.Origin{Console: a.origin(names[0], a.cfg.PublicURL), Mesh: a.origin(names[1], a.cfg.MeshPublicURL)}
	if a.ca != nil {
		o.Pin, o.KeyPin = a.ca.Pin(), a.ca.KeyPin()
	}
	a.cur.Store(&o)
}

// origin is the name on the port the server's own public URL uses, when that
// URL is a name too (the same listener); an IP install's names use the
// default port.
func (a *addedOrigins) origin(name string, like *url.URL) string {
	host := name
	if like != nil && net.ParseIP(like.Hostname()) == nil && like.Port() != "" {
		host = net.JoinHostPort(name, like.Port())
	}
	return originString(&url.URL{Scheme: "https", Host: host})
}

// load is nil-safe: a server built without the console's names has none.
func (a *addedOrigins) load() *httpapi.Origin {
	if a == nil {
		return nil
	}
	return a.cur.Load()
}

// All lists the added origin, if any.
func (a *addedOrigins) All() []httpapi.Origin {
	if o := a.load(); o != nil {
		return []httpapi.Origin{*o}
	}
	return nil
}

// Consoles is the console origin, for the session check.
func (a *addedOrigins) Consoles() []string {
	if o := a.load(); o != nil {
		return []string{o.Console}
	}
	return nil
}

// Meshes is the remote-access origin, for the framing policy.
func (a *addedOrigins) Meshes() []string {
	if o := a.load(); o != nil && o.Mesh != "" {
		return []string{o.Mesh}
	}
	return nil
}

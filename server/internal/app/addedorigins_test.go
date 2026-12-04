package app

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/config"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
)

// A name added while the server runs is routed as an origin, on the port of
// the public URL, and stops being routed when removed (ADR-0061, DNS to DNS).
func TestRouterRoutesAnAddedPair(t *testing.T) {
	cfg := &config.Config{PublicURL: mustURL("https://rmm.example.net:8443"), MeshPublicURL: mustURL("https://mesh.rmm.example.net:8443")}
	added := newAddedOrigins(cfg, nil)
	rt := newRouter([]httpapi.Origin{{Console: "https://rmm.example.net:8443", Mesh: "https://mesh.rmm.example.net:8443"}})
	rt.added = added.All

	if _, ok := rt.match("rmm.example.com:8443"); ok {
		t.Fatal("a name nobody added is routed")
	}
	added.Set([]string{"rmm.example.com", "mesh.rmm.example.com"})
	r, ok := rt.match("rmm.example.com:8443")
	if !ok || r.mesh || r.origin.Console != "https://rmm.example.com:8443" {
		t.Fatalf("console name: %+v %v", r, ok)
	}
	if r, ok := rt.match("mesh.rmm.example.com:8443"); !ok || !r.mesh {
		t.Fatalf("remote-access name: %+v %v", r, ok)
	}
	if _, ok := rt.match("rmm.example.net:8443"); !ok {
		t.Error("the configured name stopped being routed")
	}
	if got := added.Consoles(); len(got) != 1 || got[0] != "https://rmm.example.com:8443" {
		t.Errorf("consoles: %v", got)
	}
	if got := added.Meshes(); len(got) != 1 || got[0] != "https://mesh.rmm.example.com:8443" {
		t.Errorf("meshes: %v", got)
	}
	added.Set(nil)
	if _, ok := rt.match("rmm.example.com:8443"); ok {
		t.Error("a removed name is still routed")
	}
}

// An IP install's added names use the public URL's port, as they share its
// listener; a nil value is empty.
func TestAddedOriginsOnAnIPInstall(t *testing.T) {
	cfg := &config.Config{PublicURL: mustURL("https://203.0.113.10:8443"), MeshPublicURL: mustURL("https://203.0.113.10:4443")}
	a := newAddedOrigins(cfg, nil)
	a.Set([]string{"rmm.example.com", "mesh.rmm.example.com"})
	if got := a.Consoles(); got[0] != "https://rmm.example.com:8443" {
		t.Errorf("console: %v", got)
	}
	if got := a.Meshes(); got[0] != "https://mesh.rmm.example.com:8443" {
		t.Errorf("mesh: %v", got)
	}
	var none *addedOrigins
	if none.All() != nil || none.Consoles() != nil || none.Meshes() != nil {
		t.Error("a missing set is not empty")
	}
}

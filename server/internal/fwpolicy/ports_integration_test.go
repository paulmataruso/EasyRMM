//go:build integration

package fwpolicy

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/fwcatalog"
)

func TestPortsReadsTheHostNeverAGuess(t *testing.T) {
	f := newFx(t, fwcatalog.Linux)
	p, err := f.svc.Ports(f.ctx, f.admin, f.device)
	if err != nil || len(p.SSH) != 0 || len(p.RDP) != 0 || p.SSH == nil {
		t.Fatalf("unreported ports must be empty lists, got %+v %v", p, err)
	}
	f.be.ports = HostPorts{SSH: []string{"22", "2222"}}
	p, err = f.svc.Ports(f.ctx, f.admin, f.device)
	if err != nil || len(p.SSH) != 2 || p.SSH[1] != "2222" {
		t.Fatalf("%+v %v", p, err)
	}
	if _, err := f.svc.Ports(f.ctx, f.user("n2@acme.test"), f.device); err == nil {
		t.Fatal("a caller with no access read the ports")
	}
}

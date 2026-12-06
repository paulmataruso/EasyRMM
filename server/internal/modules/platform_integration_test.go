//go:build integration

package modules_test

import (
	"errors"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
)

// WP-M1: a non-role module carries a platform, and OfferedWithoutRole skips only the role check.
func TestOfferedPlatformAndWithoutRole(t *testing.T) {
	f := newFixture(t)
	lnx := f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, 'lnx1', 'lnx1', 'linux', $3, now(), now()) RETURNING id`, f.acme, f.hq, make([]byte, 32))
	if _, err := f.svc.Offered(f.ctx, f.orgAdmin, lnx, modules.LinuxSSH); err != nil {
		t.Errorf("linux_ssh on a Linux computer: %v", err)
	}
	if _, err := f.svc.Offered(f.ctx, f.orgAdmin, f.dev, modules.LinuxSSH); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("linux_ssh on a Windows computer: %v, want not found", err)
	}
	if _, err := f.svc.Offered(f.ctx, f.orgAdmin, lnx, modules.NTP); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a Windows module on a Linux computer: %v, want not found", err)
	}
	// A Windows Server that reported no role: Offered refuses, OfferedWithoutRole passes.
	if _, err := f.svc.Offered(f.ctx, f.orgAdmin, f.dev, modules.DNS); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("Offered without the role: %v", err)
	}
	if d, err := f.svc.OfferedWithoutRole(f.ctx, f.orgAdmin, f.dev, modules.DNS); err != nil || d.ID != f.dev {
		t.Errorf("OfferedWithoutRole on a Windows Server: %v", err)
	}
	// It still needs the view permission, the toggle and a Windows computer.
	if _, err := f.svc.OfferedWithoutRole(f.ctx, f.tech, f.dev, modules.DNS); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a technician has no dns.view: %v", err)
	}
	if _, err := f.svc.OfferedWithoutRole(f.ctx, f.orgAdmin, lnx, modules.DNS); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a Linux computer: %v", err)
	}
	if err := f.svc.SetEnabled(f.ctx, f.orgAdmin, modules.AtSite, f.hq, modules.DNS, false); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.OfferedWithoutRole(f.ctx, f.orgAdmin, f.dev, modules.DNS); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("toggled off: %v", err)
	}
}

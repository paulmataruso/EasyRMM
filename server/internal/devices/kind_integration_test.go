//go:build integration

package devices_test

import (
	"context"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A device carries its kind (ADR-0053) and whether the caller may set it, so
// the console can show the control only where it works.
func TestDeviceShowsItsKindAndWhoMaySetIt(t *testing.T) {
	w := newWorld(t)
	ctx := context.Background()
	w.exec(t, `INSERT INTO devices (organization_id, site_id, name, platform, os_description, role) VALUES ($1, $2, 'set', 'linux', 'Ubuntu 24.04', 'workstation')`, w.acme, w.hq)
	w.exec(t, `INSERT INTO devices (organization_id, site_id, name, platform, os_description, agent_role) VALUES ($1, $2, 'reported', 'windows', 'Windows 11 Pro', 'server')`, w.acme, w.hq)
	w.exec(t, `INSERT INTO devices (organization_id, site_id, name, platform, os_description) VALUES ($1, $2, 'guessed', 'windows', 'Microsoft Windows Server 2025')`, w.acme, w.hq)

	list, err := w.svc.List(ctx, w.sys, devices.Query{})
	if err != nil {
		t.Fatal(err)
	}
	got := map[string][2]any{}
	for _, d := range list {
		got[d.Name] = [2]any{d.Kind, d.KindSet}
		if !d.CanSetKind {
			t.Errorf("%s: the system cannot set the kind", d.Name)
		}
	}
	for name, want := range map[string][2]any{
		"set":      {"workstation", true},
		"reported": {"server", false},
		"guessed":  {"server", false},
	} {
		if got[name] != want {
			t.Errorf("%s: %v, want %v", name, got[name], want)
		}
	}

	// Only those who manage monitoring at the site are offered it.
	for role, want := range map[rbac.Role]bool{rbac.RoleOrgAdmin: true, rbac.RoleReadOnly: false} {
		c := user(t, rbac.Assignment{Role: role, OrganizationID: w.acme})
		list, err := w.svc.List(ctx, c, devices.Query{})
		if err != nil || len(list) == 0 {
			t.Fatalf("%s: %d %v", role, len(list), err)
		}
		for _, d := range list {
			if d.CanSetKind != want {
				t.Errorf("%s sees %s with canSetKind %v, want %v", role, d.Name, d.CanSetKind, want)
			}
		}
	}
}

//go:build integration

package jobs

import (
	"errors"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The ensure-package-managers step (ADR-0112): a hidden PowerShell job on one
// Windows computer, audited with its trigger, refused where the caller may not
// manage software or the computer is not Windows, and the same script as the
// one in the source.
func TestEnsurePackageManagers(t *testing.T) {
	f := newFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	win := f.device(f.hq, "HQ-WIN", "windows")
	lnx := f.device(f.hq, "HQ-LNX", "linux")
	branch := f.device(f.branch, "BR-WIN", "windows")
	f.online(win, 0)

	if err := f.svc.EnsurePackageManagers(f.ctx, viewer, win, "repair"); !errors.Is(err, apperr.ErrInvalid) && !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("a viewer started the step: %v", err)
	}
	if err := f.svc.EnsurePackageManagers(f.ctx, tech, lnx, "repair"); err == nil || !strings.Contains(err.Error(), "Windows") && !errors.Is(err, apperr.ErrInvalid) {
		t.Fatalf("a Linux computer took the step: %v", err)
	}
	if err := f.svc.EnsurePackageManagers(f.ctx, tech, branch, "repair"); err == nil {
		t.Fatal("a computer in a site the technician has no part in took the step")
	}
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE kind = 'software_search'`); n != "0" {
		t.Fatalf("%s jobs after refusals", n)
	}

	if err := f.svc.EnsurePackageManagers(f.ctx, tech, win, "repair"); err != nil {
		t.Fatal(err)
	}
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE kind = 'software_search' AND hidden AND shell = 'powershell'`); n != "1" {
		t.Fatalf("%s hidden PowerShell jobs", n)
	}
	if got := f.str(`SELECT body FROM jobs WHERE kind = 'software_search'`); got != adminOnlyScript+ensureManagersScript {
		t.Fatal("the job does not carry the step's script")
	}
	if n := f.str(`SELECT count(*)::text FROM audit_log WHERE action = 'software.package_managers_ensure' AND details->>'trigger' = 'repair'`); n != "1" {
		t.Fatalf("%s audit records of the step", n)
	}

	// The server's own sweep is the system caller, and its records say so.
	if err := f.svc.EnsurePackageManagers(f.ctx, access.System("package managers"), win, "automatic"); err != nil {
		t.Fatal(err)
	}
	if n := f.str(`SELECT count(*)::text FROM audit_log WHERE action = 'software.package_managers_ensure' AND details->>'trigger' = 'automatic'`); n != "1" {
		t.Fatalf("%s audit records of the sweep", n)
	}

	// The agent is sent the job, signed, to run in PowerShell.
	p := f.answerSearch(win, "succeeded", 0, "Result: winget 1.30 works.")
	if p.Shell != agentproto.ShellPowerShell || p.Script != adminOnlyScript+ensureManagersScript || p.TimeoutSeconds != ensureManagersTimeout {
		t.Fatalf("job sent: shell=%s timeout=%d", p.Shell, p.TimeoutSeconds)
	}
}

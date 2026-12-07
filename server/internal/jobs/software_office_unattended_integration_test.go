//go:build integration

package jobs

import (
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A policy run or a scheduled step is unattended: the job refuses the options
// that lose data (ADR-0105 D9), even if a stored choice carries them.
func TestOfficeUnattendedJob(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	win := f.device(f.hq, "HQ-WIN11", "windows")
	f.inventory(win, "Windows 11 Pro 23H2", "22631.4460")
	job := func(mut func(*office.Request), unattended bool) error {
		_, err := f.svc.CreateSoftwareJob(f.ctx, admin, SoftwareInput{DeviceIDs: []uuid.UUID{win}, Unattended: unattended,
			Software: Software{Action: ActionInstall, Manager: ManagerOffice, Office: ltsc2024(mut)}})
		return err
	}
	closeApps := func(r *office.Request) { r.CloseApps = true }
	removeOld := func(r *office.Request) { r.RemoveOld = office.RemoveBoth }
	if err := job(closeApps, false); err != nil {
		t.Fatalf("one-off closeApps refused: %v", err)
	}
	fieldErr(t, job(closeApps, true), "office.closeApps", "cannot close open Office apps")
	fieldErr(t, job(removeOld, true), "office.removeOld", "cannot remove other Office versions")
	if err := job(nil, true); err != nil {
		t.Fatalf("safe unattended job refused: %v", err)
	}
}

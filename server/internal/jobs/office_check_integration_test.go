//go:build integration

package jobs

import (
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// TestCheckOfficeDevices: the review page's check gives one verdict per
// computer, makes no job and changes nothing, and follows the same
// device rules as creating the job.
func TestCheckOfficeDevices(t *testing.T) {
	f := newFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	win11 := f.device(f.hq, "HQ-WIN11", "windows")
	srv19 := f.device(f.hq, "HQ-SRV19", "windows")
	silent := f.device(f.hq, "HQ-NEW", "windows")
	lnx := f.device(f.hq, "HQ-LNX", "linux")
	f.inventory(win11, "Windows 11 Pro 23H2", "22631.4460")
	f.inventory(srv19, "Windows Server 2019 Standard", "17763.5000")
	in := func(req *office.Request, devs ...uuid.UUID) SoftwareInput {
		return SoftwareInput{DeviceIDs: devs, Software: Software{Action: ActionInstall, Manager: ManagerOffice, Office: req}}
	}
	jobsBefore := f.str(`SELECT count(*)::text FROM jobs`)

	vs, err := f.svc.CheckOfficeDevices(f.ctx, tech, in(ltsc2024(nil), win11, srv19, silent))
	if err != nil || len(vs) != 3 {
		t.Fatalf("%+v, %v", vs, err)
	}
	by := map[string]OfficeDeviceVerdict{}
	for _, v := range vs {
		by[v.Name] = v
	}
	if v := by["HQ-WIN11"]; v.DeviceID != win11 || !v.Allowed || v.Reason != "" {
		t.Errorf("Windows 11: %+v", v)
	}
	if v := by["HQ-SRV19"]; v.DeviceID != srv19 || v.Allowed || !strings.HasPrefix(v.Reason, "Office LTSC 2024 is not supported on Windows Server 2019") {
		t.Errorf("Server 2019: %+v", v)
	}
	if v := by["HQ-NEW"]; v.DeviceID != silent || v.Allowed || !strings.HasPrefix(v.Reason, "It has not reported its Windows version") {
		t.Errorf("no inventory: %+v", v)
	}
	if n := f.str(`SELECT count(*)::text FROM jobs`); n != jobsBefore {
		t.Errorf("the check made a job: %s then %s", jobsBefore, n)
	}

	// An action that names no product skips the matrix: everyone is allowed.
	vs, err = f.svc.CheckOfficeDevices(f.ctx, tech, SoftwareInput{DeviceIDs: []uuid.UUID{srv19}, Software: Software{Action: "uninstall", Manager: ManagerOffice,
		Office: &office.Request{Activation: office.Activation{Mode: office.ModeSignin}}}})
	if err != nil || len(vs) != 1 || !vs[0].Allowed {
		t.Errorf("uninstall: %+v, %v", vs, err)
	}

	// The same refusals as the job: a bad request, a Linux computer, a person who cannot manage software.
	_, err = f.svc.CheckOfficeDevices(f.ctx, tech, in(ltsc2024(func(r *office.Request) { r.AcceptEULA = false }), win11))
	fieldErr(t, err, "office.acceptEula", "licence terms")
	_, err = f.svc.CheckOfficeDevices(f.ctx, tech, in(ltsc2024(nil)))
	fieldErr(t, err, "deviceIds", "")
	_, err = f.svc.CheckOfficeDevices(f.ctx, tech, in(ltsc2024(nil), lnx))
	fieldErr(t, err, "deviceIds", "Microsoft Office runs on Windows; HQ-LNX is not a Windows device.")
	_, err = f.svc.CheckOfficeDevices(f.ctx, viewer, in(ltsc2024(nil), win11))
	fieldErr(t, err, "deviceIds", "You cannot manage software on HQ-WIN11.")
	outsider := f.user("globex@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.globex, SiteID: f.plant})
	_, err = f.svc.CheckOfficeDevices(f.ctx, outsider, in(ltsc2024(nil), win11))
	fieldErr(t, err, "deviceIds", "does not exist or is not visible")
}

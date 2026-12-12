//go:build integration

package jobs

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

type fakeFeed map[string]bool

func (f fakeFeed) Known(channel, version string) bool { return f[channel+" "+version] }

// inventory gives a device the OS facts the matrix reads.
func (f *fixture) inventory(dev uuid.UUID, name, kernel string) {
	f.t.Helper()
	data, _ := json.Marshal(map[string]any{"os": map[string]string{"name": name, "kernel": kernel}})
	f.exec(`INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64), $2)`, dev, data)
	f.exec(`UPDATE devices SET agent_arch = 'amd64' WHERE id = $1`, dev)
}

func ltsc2024(extra func(*office.Request)) *office.Request {
	r := &office.Request{
		Products: []string{"ProPlus2024Volume"}, Channel: "PerpetualVL2024", Languages: []string{"en-us"},
		Activation: office.Activation{Mode: office.ModeKMS, KMSHost: "kms.example.com"}, AcceptEULA: true,
	}
	if extra != nil {
		extra(r)
	}
	return r
}

// An Office job carries the resolved choices as one JSON argument, is
// refused before it exists for a computer the support matrix rejects, and
// follows the software job's permission and organization rules (ADR-0105).
func TestOfficeJobs(t *testing.T) {
	f := newFixture(t)
	f.svc.SetOfficeFeed(fakeFeed{"Current 16.0.19000.20000": true})
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	win11 := f.device(f.hq, "HQ-WIN11", "windows")
	srv19 := f.device(f.hq, "HQ-SRV19", "windows")
	srv22 := f.device(f.hq, "HQ-SRV22", "windows")
	silent := f.device(f.hq, "HQ-NEW", "windows")
	lnx := f.device(f.hq, "HQ-LNX", "linux")
	f.inventory(win11, "Windows 11 Pro 23H2", "22631.4460")
	f.inventory(srv19, "Windows Server 2019 Standard", "17763.5000")
	f.inventory(srv22, "Windows Server 2022 Standard", "20348.2000")
	in := func(req *office.Request, devs ...uuid.UUID) SoftwareInput {
		return SoftwareInput{DeviceIDs: devs, Software: Software{Action: ActionInstall, Manager: ManagerOffice, Office: req}}
	}

	job, err := f.svc.CreateSoftwareJob(f.ctx, tech, in(ltsc2024(nil), win11, srv22))
	if err != nil {
		t.Fatal(err)
	}
	if job.Kind != KindSoftware || job.Software == nil || job.Software.Manager != ManagerOffice || job.Software.Package != "ProPlus2024Volume" ||
		job.Shell != agentproto.ShellPowerShell || job.Body != adminOnlyScript+officeScript ||
		job.TimeoutSeconds != DefaultOfficeTimeout || job.Total != 2 || job.ArgCount != 1 ||
		!strings.HasPrefix(job.ScriptName, "Install Office LTSC Professional Plus 2024") {
		t.Errorf("job %+v", job)
	}
	resp, err := f.svc.Poll(f.ctx, win11, nil)
	if err != nil || len(resp.Jobs) != 1 {
		t.Fatalf("poll %+v, %v", resp, err)
	}
	p, err := agentproto.VerifyJob(f.key, resp.Jobs[0], win11.String(), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	var arg office.ScriptInput
	if len(p.Args) == 1 {
		arg, err = decodeOfficeArg(p.Args[0])
	}
	if len(p.Args) != 1 || err != nil || arg.TimeoutSeconds != DefaultOfficeTimeout {
		t.Fatalf("args %q: %v", p.Args, err)
	}
	if arg.Action != office.ActionInstall || arg.Products[0] != "ProPlus2024Volume" || arg.Channel != "PerpetualVL2024" || arg.Edition != "64" ||
		arg.Activation.Mode != "kms" || arg.Activation.KMSHost != "kms.example.com" || arg.Activation.KMSPort != 1688 || !arg.AcceptEULA {
		t.Errorf("input %+v", arg)
	}
	audited := f.str(`SELECT details::text FROM audit_log WHERE action = 'device.software_action' AND device_id = $1`, win11)
	for _, s := range []string{`"manager": "office"`, `"ProPlus2024Volume"`, `"channel": "PerpetualVL2024"`, `"kmsHost": "kms.example.com"`, `"kmsPort": 1688`,
		`"removeOld": "none"`, `"closeApps": false`, `"acceptEula": true`, job.ID.String()} {
		if !strings.Contains(audited, s) {
			t.Errorf("audit %s lacks %s", audited, s)
		}
	}

	// The support matrix refuses before any job is made, naming the device.
	n := f.str(`SELECT count(*)::text FROM jobs`)
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, in(ltsc2024(nil), win11, srv19))
	fieldErr(t, err, "office.os", "HQ-SRV19: Office LTSC 2024 is not supported on Windows Server 2019")
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, in(ltsc2024(nil), silent))
	fieldErr(t, err, "office.os", "HQ-NEW: It has not reported its Windows version")
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, in(ltsc2024(nil), srv19, silent))
	fieldErr(t, err, "office.os", "and 1 more device")
	// 32-bit Office needs nothing of the architecture here, but a wrong one is refused by the matrix; the same
	// computer takes Office LTSC 2021.
	ok21 := ltsc2024(func(r *office.Request) { r.Products, r.Channel = []string{"ProPlus2021Volume"}, "PerpetualVL2021" })
	if _, err := f.svc.CreateSoftwareJob(f.ctx, tech, in(ok21, srv19)); err != nil {
		t.Errorf("LTSC 2021 on Server 2019: %v", err)
	}
	n2 := f.str(`SELECT count(*)::text FROM jobs`)
	if n2 != "2" || n != "1" {
		t.Errorf("jobs %s then %s", n, n2)
	}

	// Request rules: contract errors are keyed office.<field>.
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, in(ltsc2024(func(r *office.Request) { r.AcceptEULA = false }), win11))
	fieldErr(t, err, "office.acceptEula", "licence terms")
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, in(ltsc2024(func(r *office.Request) { r.Activation.KMSHost = "-x; calc" }), win11))
	fieldErr(t, err, "office.activation.kmsHost", "")
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, in(nil, win11))
	fieldErr(t, err, "office", "Choose what to install")
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, SoftwareInput{DeviceIDs: []uuid.UUID{win11}, Software: Software{Action: "upgrade", Manager: ManagerOffice, Office: ltsc2024(nil)}})
	fieldErr(t, err, "action", "")
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, SoftwareInput{DeviceIDs: []uuid.UUID{win11}, Software: Software{Action: ActionInstall, Manager: ManagerOffice, Package: "other", Office: ltsc2024(nil)}})
	fieldErr(t, err, "package", "first Office product")
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, SoftwareInput{DeviceIDs: []uuid.UUID{win11}, Software: Software{Action: ActionInstall, Manager: ManagerOffice, Version: "1.0", Office: ltsc2024(nil)}})
	fieldErr(t, err, "version", "Office options")

	// A pinned build must be in the feed.
	m365 := func(version string) *office.Request {
		return &office.Request{Products: []string{"O365ProPlusRetail"}, Channel: "Current", Version: version, Languages: []string{"en-us"},
			Activation: office.Activation{Mode: office.ModeSignin}, AcceptEULA: true}
	}
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, in(m365("16.0.19999.20000"), win11))
	fieldErr(t, err, "office.version", "not in the release list")
	if _, err := f.svc.CreateSoftwareJob(f.ctx, tech, in(m365("16.0.19000.20000"), win11)); err != nil {
		t.Errorf("a listed build: %v", err)
	}
	f.svc.SetOfficeFeed(nil)
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, in(m365("16.0.19000.20000"), win11))
	fieldErr(t, err, "office.version", "not in the release list")
	if _, err := f.svc.CreateSoftwareJob(f.ctx, tech, in(m365(""), win11)); err != nil {
		t.Errorf("newest without a feed: %v", err)
	}

	// Actions on what is installed name no product and skip the matrix.
	if _, err := f.svc.CreateSoftwareJob(f.ctx, tech, SoftwareInput{DeviceIDs: []uuid.UUID{srv19}, Software: Software{Action: "uninstall", Manager: ManagerOffice,
		Office: &office.Request{Activation: office.Activation{Mode: office.ModeSignin}}}}); err != nil {
		t.Errorf("uninstall: %v", err)
	}

	// Devices and callers: Windows only, software.manage, the caller's own devices.
	_, err = f.svc.CreateSoftwareJob(f.ctx, tech, in(ltsc2024(nil), lnx))
	fieldErr(t, err, "deviceIds", "Microsoft Office runs on Windows; HQ-LNX is not a Windows device.")
	_, err = f.svc.CreateSoftwareJob(f.ctx, viewer, in(ltsc2024(nil), win11))
	fieldErr(t, err, "deviceIds", "You cannot manage software on HQ-WIN11.")
	outsider := f.user("globex@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.globex, SiteID: f.plant})
	_, err = f.svc.CreateSoftwareJob(f.ctx, outsider, in(ltsc2024(nil), win11))
	fieldErr(t, err, "deviceIds", "does not exist or is not visible")
}

// A saved entry named in the request must be an Office entry of the device's
// own organization.
func TestOfficeSavedFrom(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	win := f.device(f.hq, "HQ-WIN11", "windows")
	f.inventory(win, "Windows 11 Pro 23H2", "22631.4460")
	own := f.id(`INSERT INTO software_catalog (organization_id, name, identifier, source, office_config) VALUES ($1, 'Office', 'Office LTSC', 'office', '{}') RETURNING id`, f.acme)
	foreign := f.id(`INSERT INTO software_catalog (organization_id, name, identifier, source, office_config) VALUES ($1, 'Office', 'Office LTSC', 'office', '{}') RETURNING id`, f.globex)
	dep := f.id(`INSERT INTO office_deployments (organization_id, name, scope, config) VALUES ($1, 'Office', 'org', '{}') RETURNING id`, f.acme)
	depForeign := f.id(`INSERT INTO office_deployments (organization_id, name, scope, config) VALUES ($1, 'Office', 'org', '{}') RETURNING id`, f.globex)
	choco := f.id(`INSERT INTO software_catalog (organization_id, name, identifier, source) VALUES ($1, '7zip', '7zip', 'choco') RETURNING id`, f.acme)
	with := func(id string) SoftwareInput {
		return SoftwareInput{DeviceIDs: []uuid.UUID{win}, Software: Software{Action: ActionInstall, Manager: ManagerOffice,
			Office: ltsc2024(func(r *office.Request) { r.Activation.SavedFrom = id })}}
	}
	if _, err := f.svc.CreateSoftwareJob(f.ctx, admin, with(own.String())); err != nil {
		t.Fatal(err)
	}
	// An Office deployment's id is a valid savedFrom (Install now), in its own organization only.
	if _, err := f.svc.CreateSoftwareJob(f.ctx, admin, with(dep.String())); err != nil {
		t.Fatalf("deployment id as savedFrom: %v", err)
	}
	_, err := f.svc.CreateSoftwareJob(f.ctx, admin, with(depForeign.String()))
	fieldErr(t, err, "office.activation.savedFrom", "does not exist")
	// Another organization's entry is invisible to an organization's admin, and refused for a
	// caller who can see both.
	_, err = f.svc.CreateSoftwareJob(f.ctx, admin, with(foreign.String()))
	fieldErr(t, err, "office.activation.savedFrom", "does not exist")
	super := f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	_, err = f.svc.CreateSoftwareJob(f.ctx, super, with(foreign.String()))
	fieldErr(t, err, "office.activation.savedFrom", "belongs to another organization")
	_, err = f.svc.CreateSoftwareJob(f.ctx, admin, with(choco.String()))
	fieldErr(t, err, "office.activation.savedFrom", "does not exist")
	_, err = f.svc.CreateSoftwareJob(f.ctx, admin, with(uuid.NewString()))
	fieldErr(t, err, "office.activation.savedFrom", "does not exist")
	_, err = f.svc.CreateSoftwareJob(f.ctx, admin, with("not-a-uuid"))
	fieldErr(t, err, "office.activation.savedFrom", "Choose a saved")
}

//go:build integration

package jobs

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A private package's job is a native job whose signed params name the
// package, and it is created only for the package's own organization and for
// what the catalog records (ADR-0092).
func TestPrivateSoftwareJobs(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	lnx := f.device(f.hq, "HQ-LNX", "linux")
	win := f.device(f.hq, "HQ-WIN", "windows")
	foreign := f.device(f.plant, "PL-LNX", "linux")
	sum := strings.Repeat("ab", 32)
	pkg := f.id(`INSERT INTO software_catalog (organization_id, name, identifier, source, file_path, file_size, sha256, installer_type)
		VALUES ($1, 'Acme Agent', 'acme-agent', 'private', 'x/y/package.deb', 4096, $2, 'deb') RETURNING id`, f.acme, sum)
	accepts := []string{agentproto.CapJobParams, agentproto.CapJobNative}
	for _, d := range []uuid.UUID{lnx, win, foreign} {
		if _, err := f.svc.Poll(f.ctx, d, accepts); err != nil {
			t.Fatal(err)
		}
	}
	sw := Software{Action: ActionInstall, Manager: ManagerPrivate, Package: "acme-agent", Version: "1.0",
		PackageID: pkg.String(), SHA256: sum, InstallerType: "deb", Size: 4096}

	job, err := f.svc.CreateSoftwareJob(f.ctx, admin, SoftwareInput{DeviceIDs: []uuid.UUID{lnx}, Software: sw})
	if err != nil {
		t.Fatal(err)
	}
	if job.Kind != KindSoftware || job.Software == nil || *job.Software != sw || job.Shell != agentproto.ShellNative || job.Body != agentproto.NativePrivateInstall {
		t.Errorf("job %+v", job)
	}
	resp, err := f.svc.Poll(f.ctx, lnx, accepts)
	if err != nil || len(resp.Jobs) != 1 {
		t.Fatalf("poll %+v, %v", resp, err)
	}
	p, err := agentproto.VerifyJob(f.key, resp.Jobs[0], lnx.String(), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	var params agentproto.PrivateInstallParams
	if err := json.Unmarshal(p.Params, &params); err != nil {
		t.Fatal(err)
	}
	if p.Shell != agentproto.ShellNative || p.Script != agentproto.NativePrivateInstall ||
		params.PackageID != pkg.String() || params.SHA256 != sum || params.InstallerType != "deb" || params.Action != ActionInstall || params.Name != "acme-agent" {
		t.Errorf("payload %+v, params %+v", p, params)
	}
	if got := f.str(`SELECT details::text FROM audit_log WHERE action = 'device.software_action' AND device_id = $1`, lnx); !strings.Contains(got, sum) {
		t.Errorf("audit %s lacks the package's hash", got)
	}

	// A device that cannot run a .deb, another organization's device, a
	// request whose hash is not the catalog's, a package that is not there,
	// and what the rules refuse.
	_, err = f.svc.CreateSoftwareJob(f.ctx, admin, SoftwareInput{DeviceIDs: []uuid.UUID{win}, Software: sw})
	if err == nil {
		t.Error("a .deb on Windows was accepted")
	}
	_, err = f.svc.CreateSoftwareJob(f.ctx, admin, SoftwareInput{DeviceIDs: []uuid.UUID{foreign}, Software: sw})
	if err == nil {
		t.Error("another organization's device was accepted")
	}
	wrong := sw
	wrong.SHA256 = strings.Repeat("cd", 32)
	_, err = f.svc.CreateSoftwareJob(f.ctx, admin, SoftwareInput{DeviceIDs: []uuid.UUID{lnx}, Software: wrong})
	fieldErr(t, err, "packageId", "changed")
	gone := sw
	gone.PackageID = uuid.NewString()
	_, err = f.svc.CreateSoftwareJob(f.ctx, admin, SoftwareInput{DeviceIDs: []uuid.UUID{lnx}, Software: gone})
	fieldErr(t, err, "packageId", "does not exist")

	// An .exe's settings come from the catalog, never the request. Without an
	// uninstall command it cannot be removed, and an agent from before the
	// settings is refused them.
	xsum := strings.Repeat("ef", 32)
	xid := f.id(`INSERT INTO software_catalog (organization_id, name, identifier, source, file_path, file_size, sha256, installer_type)
		VALUES ($1, 'Setup', 'Setup', 'private', 'blobs/ef/x', 10, $2, 'exe') RETURNING id`, f.acme, xsum)
	exe := Software{Action: ActionUninstall, Manager: ManagerPrivate, Package: "Setup", PackageID: xid.String(), SHA256: xsum,
		InstallerType: agentproto.PackageEXE, Size: 10}
	_, err = f.svc.CreateSoftwareJob(f.ctx, admin, SoftwareInput{DeviceIDs: []uuid.UUID{win}, Software: exe})
	fieldErr(t, err, "action", ".exe")
	f.id(`UPDATE software_catalog SET install_args = '/VERYSILENT', uninstall_run = 'C:\a\un.exe /S', detect_kind = 'file',
		detect_value = 'C:\a\a.exe' WHERE id = $1 RETURNING id`, xid)
	_, err = f.svc.CreateSoftwareJob(f.ctx, admin, SoftwareInput{DeviceIDs: []uuid.UUID{win}, Software: exe})
	fieldErr(t, err, "deviceIds", "update the agent")
	newer := append(slices.Clone(accepts), agentproto.CapPrivateInstallV2)
	if _, err := f.svc.Poll(f.ctx, win, newer); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.CreateSoftwareJob(f.ctx, admin, SoftwareInput{DeviceIDs: []uuid.UUID{win}, Software: exe}); err != nil {
		t.Fatal(err)
	}
	resp, err = f.svc.Poll(f.ctx, win, newer)
	if err != nil || len(resp.Jobs) != 1 {
		t.Fatalf("poll %+v, %v", resp, err)
	}
	p, err = agentproto.VerifyJob(f.key, resp.Jobs[0], win.String(), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	params = agentproto.PrivateInstallParams{}
	if err := json.Unmarshal(p.Params, &params); err != nil {
		t.Fatal(err)
	}
	if params.InstallArgs != "/VERYSILENT" || params.UninstallCommand != `C:\a\un.exe /S` || params.Detect == nil || params.Detect.Kind != "file" {
		t.Errorf("params %+v", params)
	}
	f.id(`UPDATE software_catalog SET enabled = false WHERE id = $1 RETURNING id`, xid)
	_, err = f.svc.CreateSoftwareJob(f.ctx, admin, SoftwareInput{DeviceIDs: []uuid.UUID{win}, Software: exe})
	fieldErr(t, err, "packageId", "turned off")
	missing := sw
	missing.PackageID, missing.SHA256 = "", ""
	_, err = f.svc.CreateSoftwareJob(f.ctx, admin, SoftwareInput{DeviceIDs: []uuid.UUID{lnx}, Software: missing})
	fieldErr(t, err, "packageId", "Choose")
}

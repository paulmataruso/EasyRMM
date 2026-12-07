//go:build integration

package jobs

import (
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Update, repair, change channel and uninstall act on the Office that is
// installed: one device, software.manage and no step-up, the action and the
// job's time limit in the script's argument, and the OS matrix only where a
// product is named.
func TestOfficeLifecycleJobs(t *testing.T) {
	f := newFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	win11 := f.device(f.hq, "HQ-WIN11", "windows")
	srv19 := f.device(f.hq, "HQ-SRV19", "windows")
	f.inventory(win11, "Windows 11 Pro 23H2", "22631.4460")
	f.inventory(srv19, "Windows Server 2019 Standard", "17763.5000")
	run := func(c access.Caller, dev uuid.UUID, action string, req *office.Request) (*Job, error) {
		pkg := "Office"
		if len(req.Products) > 0 {
			pkg = req.Products[0]
		}
		return f.svc.CreateSoftwareJob(f.ctx, c, SoftwareInput{DeviceIDs: []uuid.UUID{dev}, TimeoutSeconds: 7200,
			Software: Software{Action: action, Manager: ManagerOffice, Package: pkg, Office: req}})
	}
	none := func(extra func(*office.Request)) *office.Request {
		r := &office.Request{Activation: office.Activation{Mode: office.ModeSignin}}
		if extra != nil {
			extra(r)
		}
		return r
	}
	type want struct {
		action, label string
		closeApps     bool
	}
	var wants []want
	for _, c := range []struct {
		want
		req *office.Request
	}{
		{want{"update", "Update Office", false}, none(func(r *office.Request) { r.AcceptEULA = true })},
		{want{"repair", "Repair Office", true}, none(func(r *office.Request) { r.CloseApps = true })},
		{want{"uninstall", "Uninstall Office", false}, none(nil)},
	} {
		job, err := run(tech, srv19, c.action, c.req)
		if err != nil {
			t.Fatalf("%s: %v", c.action, err)
		}
		if job.Kind != KindSoftware || job.ScriptName != c.label || job.TimeoutSeconds != 7200 || job.ArgCount != 1 {
			t.Errorf("%s: job %+v", c.action, job)
		}
		wants = append(wants, c.want)
	}

	// The device gets each as base64 of the JSON, with the time limit in it.
	resp, err := f.svc.Poll(f.ctx, srv19, nil)
	if err != nil || len(resp.Jobs) != len(wants) {
		t.Fatalf("poll %+v, %v", resp, err)
	}
	for i, w := range wants {
		p, err := agentproto.VerifyJob(f.key, resp.Jobs[i], srv19.String(), time.Now())
		if err != nil || len(p.Args) != 1 {
			t.Fatalf("%s: %+v, %v", w.action, p, err)
		}
		in, err := decodeOfficeArg(p.Args[0])
		if err != nil || string(in.Action) != w.action || in.TimeoutSeconds != 7200 || in.CloseApps != w.closeApps || len(in.Products) != 0 {
			t.Errorf("%s: argument %+v, %v", w.action, in, err)
		}
	}

	// Changing the channel names the products and passes the matrix: Microsoft 365 is not for Server 2019.
	change := none(func(r *office.Request) {
		r.Products, r.Channel, r.AcceptEULA = []string{"O365ProPlusRetail"}, "MonthlyEnterprise", true
	})
	job, err := run(tech, win11, "change_channel", change)
	if err != nil || !strings.HasPrefix(job.ScriptName, "Change the channel of ") {
		t.Fatalf("change channel: %+v, %v", job, err)
	}
	_, err = run(tech, srv19, "change_channel", change)
	fieldErr(t, err, "office.os", "HQ-SRV19")
	_, err = run(tech, win11, "change_channel", none(func(r *office.Request) { r.Products, r.AcceptEULA = []string{"O365ProPlusRetail"}, true }))
	fieldErr(t, err, "office.channel", "Choose the channel")
	_, err = run(tech, win11, "update", none(nil))
	fieldErr(t, err, "office.acceptEula", "licence terms")
	_, err = run(tech, win11, "uninstall", none(func(r *office.Request) { r.RemoveOld = office.RemoveBoth }))
	fieldErr(t, err, "office.removeOld", "only done while installing")

	// Permission: software.manage, on the caller's own devices.
	_, err = run(viewer, win11, "uninstall", none(nil))
	fieldErr(t, err, "deviceIds", "You cannot manage software on HQ-WIN11.")
}

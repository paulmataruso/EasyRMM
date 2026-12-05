//go:build integration

package jobs

import (
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv"
)

// The foundation's Hyper-V actions through the real winmod path (ADR-0099): who may run which action, the typed
// confirmation of the computer's name for the tools install, its step-up, and the development scope.
func TestWinmodHyperVFoundation(t *testing.T) {
	f := newFixture(t)
	cat, err := winmod.NewCatalog(hyperv.Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: raw})
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	f.svc.SetWinmod(cat, modules.New(f.db, audit.New(f.db, time.Now), log), sealer)
	f.svc.SetStepUp(stepUpStub{})

	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	orgAdmin := f.user("oa@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	ro := f.user("ro@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	jobs := func() int { return f.count(`SELECT count(*) FROM jobs`) }
	run := func(c access.Caller, action, params, confirm string) error {
		_, err := f.svc.RunWinmod(f.ctx, c, WinmodInput{DeviceID: dev, Action: action, Params: json.RawMessage(params), Confirm: confirm})
		return err
	}

	// Every read needs hyperv.view: a Technician reads, Read-Only holds none.
	reads := map[string]string{
		"hyperv.status": ``, "hyperv.inventory": ``, "hyperv.tasks": ``, "hyperv.vm_list": `{"pageSize":10}`,
		"hyperv.vm_get": `{"vmId":"e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"}`,
	}
	for action, params := range reads {
		fieldErr(t, run(ro, action, params, ""), "deviceIds", "cannot")
		if err := run(tech, action, params, ""); err != nil {
			t.Errorf("a Technician runs %s: %v", action, err)
		}
	}
	// The file browser and the tools install are hyperv.manage: Site Administrators and above.
	fieldErr(t, run(tech, "hyperv.host_browse", ``, ""), "deviceIds", "cannot")
	if err := run(siteAdmin, "hyperv.host_browse", `{"path":"C:\\HyperV"}`, ""); err != nil {
		t.Errorf("a Site Administrator browses: %v", err)
	}
	// A path a cmdlet could read as a pattern is refused before a job exists.
	before := jobs()
	for _, bad := range []string{`{"path":"C:\\a[1]"}`, `{"path":"C:\\x\\..\\y"}`, `{"path":"relative"}`} {
		if run(siteAdmin, "hyperv.host_browse", bad, "") == nil {
			t.Errorf("%s was accepted", bad)
		}
	}
	if jobs() != before {
		t.Error("a refused path left a job")
	}

	// tools_install: tier 3 (typed name of the computer, then a step-up), hyperv.manage.
	const params, confirm = `{"device":"HV-HOST"}`, "hyperv.tools_install:HV-HOST"
	fieldErr(t, run(tech, "hyperv.tools_install", params, confirm), "deviceIds", "cannot")
	for _, c := range []string{"", "hyperv.tools_install", "hyperv.tools_install:OTHER"} {
		fieldErr(t, run(siteAdmin, "hyperv.tools_install", params, c), "confirm", confirm)
	}
	fieldErr(t, run(siteAdmin, "hyperv.tools_install", `{"device":"OTHER"}`, "hyperv.tools_install:OTHER"), "confirm", "not the computer's name")
	before = jobs()
	f.svc.SetStepUp(stepUpStub{err: errors.New("step up required")})
	if err := run(siteAdmin, "hyperv.tools_install", params, confirm); err == nil {
		t.Error("the tools were installed without a step-up")
	}
	if jobs() != before {
		t.Error("a refused tier 3 action left a job")
	}
	f.svc.SetStepUp(stepUpStub{})
	if err := run(orgAdmin, "hyperv.tools_install", params, confirm); err != nil {
		t.Errorf("with the step-up: %v", err)
	}
	if n := f.count(`SELECT count(*) FROM jobs WHERE kind = 'winmod' AND script_name = 'Install the Hyper-V PowerShell tools'`); n != 1 {
		t.Errorf("%d tools_install jobs", n)
	}

	// An organization outside the development scope does not find the module.
	restore := devscope.Set(uuid.New())
	err = run(siteAdmin, "hyperv.vm_list", ``, "")
	restore()
	if e, ok := apperr.As(err); err == nil || (ok && e.Kind == apperr.KindInvalid && e.Fields["deviceIds"] == "") {
		t.Errorf("outside the development scope: %v", err)
	}
}

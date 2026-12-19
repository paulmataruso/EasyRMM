//go:build integration

package jobs

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

const (
	nwVM  = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"
	nwSw  = "0f6c1b0a-5d0e-4a4e-9a8e-1f2d3c4b5a69"
	nwNic = "5a2f0c3e-7b1d-4c58-8f19-6a9b0e1d2c3f"
)

// The switch and adapter actions through the real winmod path (ADR-0099, WP-N): who may run each, the typed confirmation (the switch's
// or the VM's name), the step-up of a removal, a request that names an object by anything but its ID, and no job for a refused request.
func TestWinmodHyperVNetworkTiers(t *testing.T) {
	f := lifecycleFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	jobs := func() int { return f.count(`SELECT count(*) FROM jobs`) }
	run := func(c access.Caller, action, p, confirm string) error {
		_, err := f.svc.RunWinmod(f.ctx, c, WinmodInput{DeviceID: dev, Action: action, Params: json.RawMessage(p), Confirm: confirm})
		return err
	}
	const create = `{"name":"Lab 1","switchType":"private"}`
	vm := `"vmId":"` + nwVM + `","vmName":"hv-guest-1"`

	// Reads: a Technician may see the switches. Changes need hyperv.manage, which a Technician does not hold.
	if err := run(tech, "hyperv.switch_list", `{}`, ""); err != nil {
		t.Errorf("a Technician reads the switches: %v", err)
	}
	before := jobs()
	for action, p := range map[string]string{
		"hyperv.switch_create": create,
		"hyperv.vm_nic_add":    `{` + vm + `}`,
		"hyperv.vm_nic_remove": `{` + vm + `,"adapterId":"` + nwNic + `"}`,
		"hyperv.vm_nic_set":    `{` + vm + `,"adapterId":"` + nwNic + `","disconnect":true}`,
	} {
		fieldErr(t, run(tech, action, p, action+":hv-guest-1"), "deviceIds", "cannot")
	}
	if jobs() != before {
		t.Error("a refused request left a job")
	}

	// Tier 1: creating a switch needs no confirmation.
	if err := run(siteAdmin, "hyperv.switch_create", create, ""); err != nil {
		t.Errorf("a Site Administrator creates a switch: %v", err)
	}
	// External switches are not made here; a name that is a pattern or a path is refused before a job exists.
	before = jobs()
	for _, bad := range []string{`{"name":"Lab","switchType":"external"}`, `{"name":"*","switchType":"private"}`, `{"name":"a[b]","switchType":"private"}`, `{"name":"a\\b","switchType":"private"}`} {
		if run(siteAdmin, "hyperv.switch_create", bad, "") == nil {
			t.Errorf("%s was accepted", bad)
		}
	}
	if jobs() != before {
		t.Error("a refused create left a job")
	}

	// Tier 2: the switch's name (the current one) is typed, not the computer's.
	const set = "hyperv.switch_set"
	setP := `{"switchId":"` + nwSw + `","switchName":"Lab 1","newName":"Lab 2"}`
	for _, c := range []string{"", set, set + ":HV-HOST", set + ":Lab 2"} {
		fieldErr(t, run(siteAdmin, set, setP, c), "confirm", set+":Lab 1")
	}
	if err := run(siteAdmin, set, setP, set+":Lab 1"); err != nil {
		t.Errorf("a switch change with the switch's name: %v", err)
	}
	// A VM and an adapter are named by ID and the VM's name is typed.
	for _, a := range []string{"hyperv.vm_nic_add", "hyperv.vm_nic_remove", "hyperv.vm_nic_set"} {
		p := `{` + vm + `,"adapterId":"` + nwNic + `","disconnect":true}`
		switch a {
		case "hyperv.vm_nic_add":
			p = `{` + vm + `,"switchId":"` + nwSw + `"}`
		case "hyperv.vm_nic_remove":
			p = `{` + vm + `,"adapterId":"` + nwNic + `"}`
		}
		fieldErr(t, run(siteAdmin, a, p, a+":HV-HOST"), "confirm", a+":hv-guest-1")
		if err := run(siteAdmin, a, p, a+":hv-guest-1"); err != nil {
			t.Errorf("%s with the VM's name: %v", a, err)
		}
		for _, bad := range []string{`{"vmId":"hv-guest-1","vmName":"x"}`, `{"vmId":"*","vmName":"x"}`, `{` + vm + `,"adapterId":"Network Adapter"}`} {
			if run(siteAdmin, a, bad, a+":x") == nil {
				t.Errorf("%s took %s", a, bad)
			}
		}
	}
	// A static address and a VLAN are held to their bounds before a job exists.
	before = jobs()
	for _, bad := range []string{
		`{` + vm + `,"adapterId":"` + nwNic + `","vlanMode":"access","vlanId":4095}`,
		`{` + vm + `,"adapterId":"` + nwNic + `","macMode":"static","mac":"01:00:5e:00:00:01"}`,
		`{` + vm + `,"adapterId":"` + nwNic + `","macMode":"static"}`,
	} {
		if run(siteAdmin, "hyperv.vm_nic_set", bad, "hyperv.vm_nic_set:hv-guest-1") == nil {
			t.Errorf("%s was accepted", bad)
		}
	}
	if jobs() != before {
		t.Error("a refused change left a job")
	}

	// Tier 3: removing a switch needs hyperv.destroy, the name typed and a step-up; nothing is queued without either.
	const rm = "hyperv.switch_remove"
	rmP := `{"switchId":"` + nwSw + `","switchName":"Lab 1"}`
	fieldErr(t, run(tech, rm, rmP, rm+":Lab 1"), "deviceIds", "cannot")
	fieldErr(t, run(siteAdmin, rm, rmP, ""), "confirm", rm+":Lab 1")
	before = jobs()
	stepUpRequired := errors.New("step up required")
	f.svc.SetStepUp(stepUpStub{err: stepUpRequired})
	if err := run(siteAdmin, rm, rmP, rm+":Lab 1"); !errors.Is(err, stepUpRequired) {
		t.Errorf("a removal without a fresh step-up: %v", err)
	}
	if jobs() != before {
		t.Error("a removal without a step-up left a job")
	}
	f.svc.SetStepUp(stepUpStub{})
	if err := run(siteAdmin, rm, rmP, rm+":Lab 1"); err != nil {
		t.Errorf("a Site Administrator removes a switch with a step-up: %v", err)
	}
}

// The external switch actions through the real winmod path (WP-X): who may run each, the typed name, the window of 180 to 300 seconds, and
// the change they open. This fixture has no changes service (package changes imports jobs), so a request that passes every check ends at
// changes_unavailable, which is where a request that opens a change goes; and no job exists for any refused request.
func TestWinmodHyperVExternalSwitchTiers(t *testing.T) {
	f := lifecycleFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	jobs := func() int { return f.count(`SELECT count(*) FROM jobs`) }
	run := func(c access.Caller, action, p, confirm string) error {
		_, err := f.svc.RunWinmod(f.ctx, c, WinmodInput{DeviceID: dev, Action: action, Params: json.RawMessage(p), Confirm: confirm})
		return err
	}
	const win = `"opId":"7d1f0a52-8a3e-4f43-9a55-3b2a9c1d0e11","windowSeconds":180`
	const create, set, rm = "hyperv.switch_external_create", "hyperv.switch_external_set", "hyperv.switch_external_remove"
	createP := `{"name":"Lab LAN","adapterId":"` + nwNic + `",` + win + `}`
	setP := `{"switchId":"` + nwSw + `","switchName":"Lab LAN","newName":"Core LAN",` + win + `}`
	rmP := `{"switchId":"` + nwSw + `","switchName":"Lab LAN",` + win + `}`
	reqs := map[string]string{create: createP, set: setP, rm: rmP}
	subject := map[string]string{create: "Lab LAN", set: "Lab LAN", rm: "Lab LAN"}
	before := jobs()

	// A Technician holds neither hyperv.manage nor hyperv.destroy: none of the three.
	for a, p := range reqs {
		fieldErr(t, run(tech, a, p, a+":"+subject[a]), "deviceIds", "cannot")
	}
	// Tier 3: the switch's own name is typed, never the computer's, and never a name a stale list had.
	for a, p := range reqs {
		for _, c := range []string{"", a, a + ":HV-HOST", a + ":other"} {
			fieldErr(t, run(siteAdmin, a, p, c), "confirm", a+":"+subject[a])
		}
	}
	// The window is required, and 180 to 300 seconds: the server cannot be made to hold a change longer, nor shorter than the probe needs.
	for a, p := range map[string]string{
		create: `{"name":"Lab LAN","adapterId":"` + nwNic + `","opId":"7d1f0a52-8a3e-4f43-9a55-3b2a9c1d0e11"}`,
		set:    `{"switchId":"` + nwSw + `","switchName":"Lab LAN","newName":"x","opId":"7d1f0a52-8a3e-4f43-9a55-3b2a9c1d0e11","windowSeconds":179}`,
		rm:     `{"switchId":"` + nwSw + `","switchName":"Lab LAN","opId":"7d1f0a52-8a3e-4f43-9a55-3b2a9c1d0e11","windowSeconds":1800}`,
	} {
		if run(siteAdmin, a, p, a+":Lab LAN") == nil {
			t.Errorf("%s took %s", a, p)
		}
	}
	// A switch and an adapter by anything but an ID, and a change that changes nothing, are refused before a job exists.
	for a, p := range map[string]string{
		create: `{"name":"Lab LAN","adapterId":"Ethernet 2",` + win + `}`,
		set:    `{"switchId":"` + nwSw + `","switchName":"Lab LAN",` + win + `}`,
		rm:     `{"switchId":"*","switchName":"Lab LAN",` + win + `}`,
	} {
		if run(siteAdmin, a, p, a+":Lab LAN") == nil {
			t.Errorf("%s took %s", a, p)
		}
	}
	if jobs() != before {
		t.Error("a refused request left a job")
	}
	// Everything right: the request reaches the change stage, where this fixture has no changes service.
	for a, p := range reqs {
		err := run(siteAdmin, a, p, a+":"+subject[a])
		if e, ok := apperr.As(err); !ok || e.Code != "changes_unavailable" {
			t.Errorf("%s with every check passed: %v", a, err)
		}
	}
	if jobs() != before {
		t.Error("a request that could not open its change left a job")
	}
}

// A change to an adapter of a clustered VM is refused with 409 before a job exists, from the inventory the server last read.
func TestWinmodHyperVNetworkClusteredGuard(t *testing.T) {
	f := lifecycleFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data)
		VALUES ($1, 'hyperv', 'hyperv.inventory', '', now(), false, $2)`, dev,
		`{"total":1,"truncated":false,"vms":[{"id":"`+nwVM+`","name":"hv-guest-1","state":"running","clustered":true,"serial":"","guid":"","macs":[]}]}`)
	before := f.count(`SELECT count(*) FROM jobs`)
	_, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.vm_nic_add", Params: json.RawMessage(`{"vmId":"` + nwVM + `","vmName":"hv-guest-1"}`), Confirm: "hyperv.vm_nic_add:hv-guest-1"})
	if err == nil || !strings.Contains(err.Error(), "clustered_vm") {
		t.Fatalf("a clustered VM: %v", err)
	}
	if f.count(`SELECT count(*) FROM jobs`) != before {
		t.Error("a refused change left a job")
	}
}

// A switch change is audited when it is asked for and again when it ends, with the old and the new values in the second row; and it
// drops the switch list, the VM and the VM list and keeps the inventory and the status.
func TestWinmodHyperVNetworkAuditAndDrops(t *testing.T) {
	f := lifecycleFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	for _, a := range []string{"hyperv.status", "hyperv.inventory", "hyperv.switch_list", "hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks"} {
		f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data)
			VALUES ($1, 'hyperv', $2, '', now(), false, '{}')`, dev, a)
	}
	have := func(action string) bool {
		return f.count(`SELECT count(*) FROM windows_module_snapshots WHERE device_id = $1 AND action = $2`, dev, action) == 1
	}
	r, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.switch_set",
		Params: json.RawMessage(`{"switchId":"` + nwSw + `","switchName":"Lab 1","notes":"new"}`), Confirm: "hyperv.switch_set:Lab 1"})
	if err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'winmod.hyperv.switch_set'`); n != 1 {
		t.Errorf("the request is audited %d times", n)
	}
	if st, err := f.svc.Start(f.ctx, dev, r.RunID); err != nil || !st.Proceed {
		t.Fatal(st, err)
	}
	out := winmodResult(`{"done":true,"old":"{\"name\":\"Lab 1\",\"notes\":\"\"}","new":"{\"name\":\"Lab 1\",\"notes\":\"new\"}"}`)
	if err := f.svc.Result(f.ctx, dev, r.RunID, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: out}); err != nil {
		t.Fatal(err)
	}
	got := f.str(`SELECT details::text FROM audit_log WHERE action = 'winmod.hyperv.switch_set.result'`)
	if !strings.Contains(got, `"old"`) || !strings.Contains(got, `"new"`) || !strings.Contains(got, "new") {
		t.Errorf("the result row lacks the old and new values: %s", got)
	}
	for _, kept := range []string{"hyperv.status", "hyperv.inventory"} {
		if !have(kept) {
			t.Errorf("%s was dropped by a switch change", kept)
		}
	}
	for _, dropped := range []string{"hyperv.switch_list", "hyperv.vm_list", "hyperv.vm_get"} {
		if have(dropped) {
			t.Errorf("%s was kept after a switch change", dropped)
		}
	}
}

// A result with a field the schema lacks is refused, not stored; the real shape is accepted.
func TestWinmodHyperVNetworkResultsAreStrict(t *testing.T) {
	f := lifecycleFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	r, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.switch_create", Params: json.RawMessage(`{"name":"Lab 1","switchType":"private"}`)})
	if err != nil {
		t.Fatal(err)
	}
	if st, err := f.svc.Start(f.ctx, dev, r.RunID); err != nil || !st.Proceed {
		t.Fatal(st, err)
	}
	bad := winmodResult(`{"done":true,"extra":1,"old":null,"new":"{}"}`)
	if err := f.svc.Result(f.ctx, dev, r.RunID, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: bad}); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM job_runs WHERE id = $1 AND status = 'succeeded'`, r.RunID); n != 0 {
		t.Error("a result with an undeclared field was accepted as a success")
	}
}

func winmodResult(data string) string {
	return `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":` + data + `,"error":null}` + "\n"
}

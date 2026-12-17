package switchchange

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/network"
)

const opID = "7d1f0a52-8a3e-4f43-9a55-3b2a9c1d0e11"

// The keep, revert and status jobs of a switch change are the hostrun change jobs; the person who keeps needs hyperv.manage.
func TestChangeModule(t *testing.T) {
	m := ChangeModuleFor(rbac.PermHyperVManage)
	if m.Name != network.ChangeModule || m.Perm != rbac.PermHyperVManage {
		t.Fatalf("%+v", m)
	}
	ch := changes.Change{ID: uuid.MustParse(opID), Module: network.ChangeModule}
	for verb, build := range map[string]func(changes.Change) jobs.NativeJob{"keep": m.Keep, "revert": m.Revert, "status": m.Status} {
		j := build(ch)
		if j.Kind != jobs.KindWindowsChange || j.Perm != rbac.PermHyperVManage || j.Platform != "windows" {
			t.Errorf("%s: %+v", verb, j)
		}
		if !strings.Contains(j.Name, "virtual switch") || strings.Contains(strings.ToLower(j.Name), "firewall") {
			t.Errorf("%s job is called %q", verb, j.Name)
		}
		if !strings.Contains(j.Body, `"verb":"`+verb+`"`) || !strings.Contains(j.Body, opID) {
			t.Errorf("%s job does not name its verb and change: %s", verb, j.Body[:min(len(j.Body), 200)])
		}
	}
}

// What a result tells the server about the host's record: armed while the deadline is ahead, refused when the host turned it down, put back
// when the change failed. A late "armed" and an unclassified failure settle nothing: the server reads the host's own record instead, and a
// result never settles a change as kept or reverted.
func TestHostRecordOf(t *testing.T) {
	now := time.Date(2026, 12, 17, 10, 0, 0, 0, time.UTC)
	ok := func(deadline time.Time) *winmod.Result {
		d, _ := json.Marshal(network.ExternalChanged{Done: true, Change: network.ExternalChange{OpID: opID, State: "armed", DeadlineUTC: deadline.Format("2006-01-02T15:04:05.000Z"), WindowSeconds: 180}})
		return &winmod.Result{OK: true, Data: d}
	}
	fail := func(code string) *winmod.Result {
		return &winmod.Result{Error: &winmod.ResultError{Code: code, Message: "m"}}
	}
	cases := []struct {
		name   string
		res    *winmod.Result
		state  string
		settle bool
	}{
		{"armed", ok(now.Add(3 * time.Minute)), changes.HostArmed, true},
		{"a result after the deadline", ok(now.Add(-time.Second)), "", false},
		{"an unreadable answer", &winmod.Result{OK: true, Data: json.RawMessage(`[]`)}, "", false},
		{"unclassified failure", fail("command_failed"), "", false},
		{"failed after arming", fail("change_failed"), changes.HostReverting, true},
		{"refused: preflight", fail("reached_over_nic"), changes.HostRefused, true},
		{"refused: another change", fail("revert_pending"), changes.HostRefused, true},
		{"refused: not armed", fail("revert_unavailable"), changes.HostRefused, true},
		// after arming a code the table does not know may mean the host is armed or changed: nothing settles it as refused
		{"unknown code", fail("timeout"), "", false},
		{"a Hyper-V error code", fail("vm_busy"), "", false},
		{"cim code after arming", fail("not_supported"), "", false},
		{"an earlier try armed it", fail("already_started"), "", false},
		{"no error and no data", &winmod.Result{}, "", false},
	}
	for _, c := range cases {
		rec, settle := HostRecordOf(c.res, now)
		if settle != c.settle || (settle && rec.State != c.state) {
			t.Errorf("%s: state %q settle %v", c.name, rec.State, settle)
		}
		if settle && (rec.State == changes.HostKept || rec.State == changes.HostReverted || rec.State == changes.HostAlreadyReverted) {
			t.Errorf("%s: an apply result settled a change as %s", c.name, rec.State)
		}
	}
	rec, _ := HostRecordOf(ok(now.Add(3*time.Minute)), now)
	if rec.Deadline == nil || !rec.Deadline.Equal(now.Add(3*time.Minute)) {
		t.Errorf("the host's deadline is not kept: %v", rec.Deadline)
	}
}

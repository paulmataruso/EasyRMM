package scan

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/compliance"
)

const health = `{"controller":"dc1","domain":"corp.test","lockedOutCount":3,
	"checks":[{"name":"replication","state":"ok"},{"name":"fsmo","state":"critical"},{"name":"services","state":"warning"},{"name":"sysvol","state":"could_not_run"}],
	"replication":{"failureCount":2}}`

func ctl(path, op string, want any) WinmodControl {
	return WinmodControl{ID: "win.ad.x", Version: 1, Ref: compliance.WinmodRef{Module: "active_directory", Action: "health_read", Path: path, Op: op, Want: want}}
}

func TestEvalWinmodJudgesOneFact(t *testing.T) {
	for _, tc := range []struct {
		name string
		c    WinmodControl
		data string
		want string
	}{
		{"a finding that is critical", ctl("checks[name=fsmo].state", compliance.OpCheckOK, nil), health, compliance.StateNotInPlace},
		{"a finding that is a warning", ctl("checks[name=services].state", compliance.OpCheckOK, nil), health, compliance.StatePartly},
		{"a finding that is ok", ctl("checks[name=replication].state", compliance.OpCheckOK, nil), health, compliance.StateInPlace},
		{"a finding that could not run", ctl("checks[name=sysvol].state", compliance.OpCheckOK, nil), health, compliance.StateUnknown},
		{"a number at most the wanted", ctl("lockedOutCount", compliance.OpLte, 5), health, compliance.StateInPlace},
		{"a number above the wanted", ctl("lockedOutCount", compliance.OpLte, 2), health, compliance.StateNotInPlace},
		{"a number at least the wanted", ctl("replication.failureCount", compliance.OpGte, 2), health, compliance.StateInPlace},
		{"equal", ctl("replication.failureCount", compliance.OpEq, 0), health, compliance.StateNotInPlace},
		{"equal as text", ctl("domain", compliance.OpEq, "corp.test"), health, compliance.StateInPlace},
		{"a path that leads nowhere is unknown", ctl("nothing.here", compliance.OpEq, 0), health, compliance.StateUnknown},
		{"an element that is not in the list is unknown", ctl("checks[name=dns].state", compliance.OpCheckOK, nil), health, compliance.StateUnknown},
		{"a filter on something that is not a list is unknown", ctl("domain[name=x].state", compliance.OpCheckOK, nil), health, compliance.StateUnknown},
		{"a null fact is unknown", ctl("lockedOutCount", compliance.OpLte, 5), `{"lockedOutCount":null}`, compliance.StateUnknown},
		{"a number compared with text is unknown", ctl("domain", compliance.OpLte, 5), health, compliance.StateUnknown},
		{"a result that is not JSON is unknown", ctl("x", compliance.OpEq, 1), `not json`, compliance.StateUnknown},
		{"no result is unknown", ctl("x", compliance.OpEq, 1), ``, compliance.StateUnknown},
		{"an unknown op is unknown", ctl("lockedOutCount", "nope", 1), health, compliance.StateUnknown},
	} {
		if got := EvalWinmod(tc.c, []byte(tc.data)); got.State != tc.want {
			t.Errorf("%s: %s, want %s", tc.name, got.State, tc.want)
		}
	}
	r := EvalWinmod(ctl("lockedOutCount", compliance.OpLte, 5), []byte(health))
	if string(r.Observed) != `{"value":3}` || r.ControlID != "win.ad.x" || r.ControlVersion != 1 {
		t.Errorf("observed %s", r.Observed)
	}
}

func TestWinmodActionsAreDistinct(t *testing.T) {
	a, b := ctl("x", "eq", 1), ctl("y", "eq", 1)
	b.Ref.Action = "privileged_members"
	got := WinmodActions([]WinmodControl{a, a, b})
	if len(got) != 2 || got[0] != "active_directory.health_read" || got[1] != "active_directory.privileged_members" {
		t.Errorf("%v", got)
	}
}

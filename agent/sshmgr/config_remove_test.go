//go:build linux

package sshmgr

import (
	"strings"
	"testing"
)

// Removing the last setting removes EasyRMM's drop-in; not keeping that puts it back.
func TestRemovingTheLastSettingRemovesTheDropIn(t *testing.T) {
	c := newComputer(t)
	if _, ec := c.apply(op1, map[string][]string{"LoginGraceTime": {"30"}, "MaxAuthTries": {"4"}}, 300); ec != "" {
		t.Fatal(ec)
	}
	if ok, _, ec, _ := c.call(`{"action":"change_keep","opId":"` + op1 + `"}`); !ok {
		t.Fatal(ec)
	}
	// One of two goes: the other stays.
	if _, ec := c.apply(op2, map[string][]string{"MaxAuthTries": {}}, 300); ec != "" {
		t.Fatal(ec)
	}
	if got := c.dropin(); !strings.Contains(got, "LoginGraceTime 30") || strings.Contains(got, "MaxAuthTries") {
		t.Errorf("drop-in: %q", got)
	}
	if ok, _, ec, _ := c.call(`{"action":"change_keep","opId":"` + op2 + `"}`); !ok {
		t.Fatal(ec)
	}
	// The last one goes: so does the file. Not kept, it comes back.
	op3 := "33333333-3333-4333-8333-333333333333"
	if _, ec := c.apply(op3, map[string][]string{"LoginGraceTime": {}}, 300); ec != "" {
		t.Fatal(ec)
	}
	if c.dropin() != "<absent>" {
		t.Errorf("drop-in left: %q", c.dropin())
	}
	if _, code := c.rt.Fire(op3); code != 0 || !strings.Contains(c.dropin(), "LoginGraceTime 30") {
		t.Errorf("revert: %d %q", code, c.dropin())
	}
}

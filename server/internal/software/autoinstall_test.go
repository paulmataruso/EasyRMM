package software

import (
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
)

func pol(entry uuid.UUID, scope string, auto, enabled bool) *Policy {
	return &Policy{ID: uuid.New(), CatalogEntryID: entry, Scope: scope, Action: ActionInstall, AutoInstall: auto, Enabled: enabled, EntryEnabled: true}
}

// The most specific scope that names a package decides; at one scope the entry that does not install wins.
func TestResolvePolicies(t *testing.T) {
	a, b := uuid.New(), uuid.New()
	orgA, siteA, groupA := pol(a, ScopeOrg, true, true), pol(a, ScopeSite, false, true), pol(a, ScopeGroup, true, true)
	orgB := pol(b, ScopeOrg, true, true)

	got := resolvePolicies([]*Policy{orgA, orgB, siteA})
	if len(got) != 2 || got[0] != siteA || got[1] != orgB {
		t.Fatalf("site opt-out: %+v", got)
	}
	if got[0].wantsAuto() || !got[1].wantsAuto() {
		t.Error("the opt-out installs, or the organization's does not")
	}
	if got = resolvePolicies([]*Policy{groupA, siteA, orgA}); len(got) != 1 || got[0] != groupA || !got[0].wantsAuto() {
		t.Fatalf("a group below an opted-out site installs again: %+v", got)
	}
	// Order does not matter.
	if got = resolvePolicies([]*Policy{orgA, siteA, groupA}); got[0] != groupA {
		t.Fatalf("order: %+v", got)
	}
	// Two at one scope: the one that does not install wins.
	off := pol(a, ScopeOrg, false, true)
	if got = resolvePolicies([]*Policy{orgA, off}); got[0] != off {
		t.Fatalf("a tie installed: %+v", got)
	}
	if got = resolvePolicies([]*Policy{off, orgA}); got[0] != off {
		t.Fatalf("a tie installed (reversed): %+v", got)
	}
	// What does not install on check-in: switched off, the entry off, a remove or update.
	for name, p := range map[string]*Policy{
		"policy off": pol(a, ScopeOrg, true, false),
		"entry off":  {CatalogEntryID: a, Scope: ScopeOrg, Action: ActionInstall, AutoInstall: true, Enabled: true},
		"remove":     {CatalogEntryID: a, Scope: ScopeOrg, Action: ActionRemove, AutoInstall: true, Enabled: true, EntryEnabled: true},
		"not auto":   pol(a, ScopeOrg, false, true),
	} {
		if p.wantsAuto() {
			t.Errorf("%s installs", name)
		}
	}
}

func TestResolveDeployments(t *testing.T) {
	mk := func(scope string, auto bool) *Deployment {
		return &Deployment{ID: uuid.New(), Scope: scope, AutoInstall: auto, Enabled: true}
	}
	org1, org2, site, group := mk(ScopeOrg, true), mk(ScopeOrg, true), mk(ScopeSite, false), mk(ScopeGroup, true)
	if got := resolveDeployments([]*Deployment{org1, org2}); len(got) != 2 {
		t.Fatalf("both of the organization's apply: %d", len(got))
	}
	if got := resolveDeployments([]*Deployment{org1, org2, site}); len(got) != 1 || got[0] != site || got[0].wantsAuto() {
		t.Fatalf("the site's decides: %+v", got)
	}
	if got := resolveDeployments([]*Deployment{org1, site, group}); len(got) != 1 || got[0] != group {
		t.Fatalf("the group's decides: %+v", got)
	}
	if got := resolveDeployments(nil); len(got) != 0 {
		t.Fatalf("none: %+v", got)
	}
	d := mk(ScopeOrg, true)
	d.Enabled = false
	if d.wantsAuto() {
		t.Error("a disabled deployment installs")
	}
}

func TestDecideAuto(t *testing.T) {
	now := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)
	later, earlier := now.Add(time.Hour), now.Add(-time.Minute)
	cases := []struct {
		name       string
		compliant  bool
		verifiable bool
		m          *autoMem
		blocked    string
		busy       bool
		want       autoDecision
	}{
		{name: "a new computer", verifiable: true, want: autoDecision{Run: true}},
		{name: "has it", compliant: true, verifiable: true, m: &autoMem{attempts: 2}, want: autoDecision{Clear: true}},
		{name: "running", verifiable: true, m: &autoMem{attempts: 1, running: true, next: &earlier}, want: autoDecision{Note: "Installing."}},
		{name: "waiting after a failure", verifiable: true, m: &autoMem{attempts: 1, next: &later}, want: autoDecision{Note: "x"}},
		{name: "back-off over", verifiable: true, m: &autoMem{attempts: 1, next: &earlier, status: "failed"}, want: autoDecision{Run: true}},
		{name: "gave up", verifiable: true, m: &autoMem{attempts: AutoMaxAttempts, next: &earlier}, want: autoDecision{Note: "x"}},
		{name: "unverifiable after a success", verifiable: false, m: &autoMem{attempts: 1, next: &earlier, status: "succeeded"}, want: autoDecision{Note: "x"}},
		{name: "unverifiable, never run", verifiable: false, want: autoDecision{Run: true}},
		{name: "verifiable but missing after a success", verifiable: true, m: &autoMem{attempts: 1, next: &earlier, status: "succeeded"}, want: autoDecision{Run: true}},
		{name: "blocked", verifiable: true, blocked: "Blocked: x", want: autoDecision{Note: "Blocked: x"}},
		{name: "site busy", verifiable: true, busy: true, want: autoDecision{Note: "x"}},
	}
	for _, c := range cases {
		got := decideAuto(now, c.compliant, c.verifiable, c.m, c.blocked, c.busy)
		if got.Run != c.want.Run || got.Clear != c.want.Clear || (c.want.Note == "") != (got.Note == "") || (c.want.Note != "x" && c.want.Note != got.Note) {
			t.Errorf("%s: %+v, want %+v", c.name, got, c.want)
		}
		if got.Run && got.Note != "" {
			t.Errorf("%s: runs with a note", c.name)
		}
	}
}

// The wait between tries grows and ends at three days; the limit is five tries.
func TestNextTry(t *testing.T) {
	now := time.Now()
	want := []time.Duration{time.Hour, 6 * time.Hour, 24 * time.Hour, 48 * time.Hour, 72 * time.Hour, 72 * time.Hour}
	for i, w := range want {
		if got := nextTry(now, i+1).Sub(now); got != w {
			t.Errorf("after try %d: %s, want %s", i+1, got, w)
		}
	}
	if got := nextTry(now, 0).Sub(now); got != time.Hour {
		t.Errorf("before any: %s", got)
	}
	if AutoMaxAttempts != 5 || !strings.Contains(decideAuto(now, false, true, &autoMem{attempts: 5}, "", false).Note, "5") {
		t.Error("the limit is not five tries")
	}
}

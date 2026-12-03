//go:build integration

package devices_test

import (
	"context"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/devices"
)

// The both-agents check on the device list (ADR-0096): the state of each
// device's EasyPatch agent, the filter for devices without a linked one, and
// who is offered the Repair that installs it.
func TestListShowsAndFiltersTheBothAgentsCheck(t *testing.T) {
	w := newWorld(t)
	ctx := context.Background()
	w.exec(t, `INSERT INTO easypatch_organizations (organization_id, easypatch_id, easypatch_name, auto_install) VALUES ($1, gen_random_uuid(), 'Acme', false)`, w.acme)
	add := func(name, platform string, org, site uuid.UUID) uuid.UUID {
		return w.insert(t, `INSERT INTO devices (organization_id, site_id, name, platform, agent_public_key, enrolled_at)
			VALUES ($1, $2, $3, $4, decode(md5($3) || md5($3), 'hex'), now()) RETURNING id`, org, site, name, platform)
	}
	linked := add("linked", "linux", w.acme, w.hq)
	w.exec(t, `INSERT INTO easypatch_devices (device_id, endpoint_id, state, linked_at) VALUES ($1, gen_random_uuid(), 'linked', now())`, linked)
	add("absent", "windows", w.acme, w.hq)
	waiting := add("waiting", "linux", w.acme, w.hq)
	w.exec(t, `INSERT INTO easypatch_installs (device_id, state, note) VALUES ($1, 'waiting', '')`, waiting)
	failed := add("failed", "linux", w.acme, w.hq)
	w.exec(t, `INSERT INTO easypatch_installs (device_id, state, error, finished_at) VALUES ($1, 'failed', 'no systemd', now())`, failed)
	unlinked := add("unlinked", "linux", w.acme, w.hq)
	w.exec(t, `INSERT INTO easypatch_devices (device_id, state, reason) VALUES ($1, 'unlinked', 'Host names differ.')`, unlinked)
	add("mac", "macos", w.acme, w.hq)
	add("unpatched org", "linux", w.globex, w.main)
	stopped := add("stopped", "linux", w.acme, w.hq)
	w.exec(t, `INSERT INTO easypatch_opt_outs (device_id) VALUES ($1)`, stopped)

	all, err := w.svc.List(ctx, w.sys, devices.Query{})
	if err != nil {
		t.Fatal(err)
	}
	got := map[string]devices.PatchingAgent{}
	for _, d := range all {
		got[d.Name] = d.PatchingAgent
	}
	for name, want := range map[string]struct{ state, reason string }{
		"linked":        {devices.PatchingLinked, ""},
		"absent":        {devices.PatchingAbsent, "automatic installs are off for the organization"},
		"waiting":       {devices.PatchingInstalling, "next check-in"},
		"failed":        {devices.PatchingInstallFailed, "no systemd"},
		"unlinked":      {devices.PatchingNotLinked, "Host names differ."},
		"mac":           {devices.PatchingNotApplicable, "Windows and Linux only"},
		"unpatched org": {devices.PatchingNotApplicable, "not patched"},
		"stopped":       {devices.PatchingNotApplicable, "stopped"},
	} {
		if got[name].State != want.state || (want.reason != "" && !strings.Contains(got[name].Reason, want.reason)) {
			t.Errorf("%s: %+v, want %s %q", name, got[name], want.state, want.reason)
		}
	}

	missing, err := w.svc.List(ctx, w.sys, devices.Query{PatchingAgent: devices.PatchingMissing})
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, d := range missing {
		names = append(names, d.Name)
	}
	if len(names) != 4 || (!strings.Contains(strings.Join(names, " "), "absent") || !strings.Contains(strings.Join(names, " "), "waiting") || !strings.Contains(strings.Join(names, " "), "failed") || !strings.Contains(strings.Join(names, " "), "unlinked")) {
		t.Errorf("the filter kept %v", names)
	}
	if _, err := w.svc.List(ctx, w.sys, devices.Query{PatchingAgent: "nope"}); err == nil {
		t.Fatal("an unknown filter was accepted")
	}
	// Repair is offered for the devices that lack the agent, to those who may manage patching.
	for _, d := range missing {
		if !d.CanInstallPatching {
			t.Errorf("%s: Repair is not offered", d.Name)
		}
	}
	for _, d := range all {
		if d.Name == "linked" && d.CanInstallPatching {
			t.Error("Repair offered to install an agent that is there")
		}
	}
}

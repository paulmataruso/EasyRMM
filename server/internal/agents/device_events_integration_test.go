//go:build integration

package agents

import (
	"net/netip"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Device events reach automations once each (ADR-0093): added at
// enrollment, online on the first heartbeat after the device was announced
// offline, removed when the device is deleted.
func TestDeviceEventsAreEmittedOnceEach(t *testing.T) {
	f := newUpdates(t, "new build", "v2")
	var got []string
	f.svc.OnDeviceEvent(func(kind string, org, device uuid.UUID) {
		if org != f.org {
			t.Errorf("%s: organization %s", kind, org)
		}
		got = append(got, kind+" "+device.String())
	})
	expect := func(want ...string) {
		t.Helper()
		if len(got) != len(want) {
			t.Fatalf("events %v, want %v", got, want)
		}
		for i := range want {
			if got[i] != want[i] {
				t.Fatalf("events %v, want %v", got, want)
			}
		}
		got = nil
	}

	d, _ := f.enroll(f.hq, "pc-9")
	expect("device_added " + d.ID.String())

	beat := func() {
		t.Helper()
		if _, err := f.svc.Heartbeat(f.ctx, d, netip.MustParseAddr("192.0.2.10"), agentproto.HeartbeatRequest{
			Facts: agentproto.Facts{Hostname: "pc-9", Platform: "linux", Arch: "amd64", AgentVersion: "v1"},
		}); err != nil {
			t.Fatal(err)
		}
	}
	// An ordinary heartbeat says nothing.
	beat()
	expect()

	// Announced offline (the automation engine does this), the next
	// heartbeat is the device coming back, and only the first.
	f.exec(`UPDATE devices SET agent_online_until = now() - interval '1 minute', offline_announced_until = now() - interval '1 minute' WHERE id = $1`, d.ID)
	beat()
	expect("device_online " + d.ID.String())
	beat()
	expect()

	// Quiet, but not announced yet: coming back is not an event.
	f.exec(`UPDATE devices SET agent_online_until = now() - interval '1 minute' WHERE id = $1`, d.ID)
	beat()
	expect()

	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.org, SiteID: f.hq})
	if _, err := f.svc.RequestRemoval(f.ctx, admin, d.ID); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.ForceRemove(f.ctx, admin, d.ID); err != nil {
		t.Fatal(err)
	}
	expect("device_removed " + d.ID.String())
}

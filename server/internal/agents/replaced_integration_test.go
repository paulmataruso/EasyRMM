//go:build integration

package agents

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// The same computer enrolled again (the same MeshAgent node) leaves two
// records; the older is marked replaced, never counts as online, and stays
// replaced when its old process keeps checking in.
func TestReenrolledComputerReplacesTheOlderRecord(t *testing.T) {
	f := newUpdates(t, "new build", "v2")
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.org, SiteID: f.hq})

	old, _ := f.enroll(f.hq, "dc-1")
	node := nodeHex()
	f.beat(old, "dc-1", node)
	stored := f.nodeOf(old.ID)
	if dev, err := devices.Lookup(f.ctx, f.db, admin, old.ID); err != nil || dev.Replaced != nil || !dev.Agent.Online {
		t.Fatalf("before: %+v %v", dev, err)
	}

	fresh, _ := f.enroll(f.hq, "dc-1")
	f.beat(fresh, "dc-1", node)

	dev, err := devices.Lookup(f.ctx, f.db, admin, old.ID)
	if err != nil {
		t.Fatal(err)
	}
	if dev.Replaced == nil || dev.Replaced.By == nil || *dev.Replaced.By != fresh.ID {
		t.Fatalf("the older record was not marked replaced by the newer: %+v", dev.Replaced)
	}
	if dev.Online || dev.Agent.Online || dev.RemoteOnline {
		t.Errorf("a replaced record counts as online: %+v", dev)
	}
	if stored == "" || f.nodeOf(fresh.ID) != stored || f.nodeOf(old.ID) != "" {
		t.Error("the node did not go to the newer record")
	}
	if got := f.count(`SELECT count(*) FROM audit_log WHERE action = 'device.replaced' AND device_id = $1`, old.ID); got != 1 {
		t.Errorf("device.replaced audited %d times", got)
	}

	// The old process, which still runs, checks in again: it neither takes the
	// node back nor comes back online.
	f.beat(old, "dc-1", node)
	f.beat(old, "dc-1", node)
	dev, _ = devices.Lookup(f.ctx, f.db, admin, old.ID)
	if dev.Replaced == nil || dev.Online || dev.Agent.Online {
		t.Errorf("an old process revived the replaced record: %+v", dev)
	}
	if f.nodeOf(fresh.ID) != stored {
		t.Error("the old process took the node back")
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'device.replaced' AND device_id = $1`, old.ID) != 1 {
		t.Error("device.replaced was audited again")
	}
	if cur, _ := devices.Lookup(f.ctx, f.db, admin, fresh.ID); cur.Replaced != nil || !cur.Agent.Online {
		t.Errorf("the newer record is marked or offline: %+v", cur)
	}

	// Removing the newer record leaves the older one replaced, without a link.
	if err := f.svc.ForceRemove(f.ctx, admin, fresh.ID); err != nil {
		t.Fatal(err)
	}
	dev, _ = devices.Lookup(f.ctx, f.db, admin, old.ID)
	if dev.Replaced == nil || dev.Replaced.By != nil {
		t.Errorf("after removing the newer record: %+v", dev.Replaced)
	}
}

// Two computers with one name are not one computer: no node in common, no
// mark.
func TestSameNameOnTwoComputersIsNotReplaced(t *testing.T) {
	f := newUpdates(t, "new build", "v2")
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.org, SiteID: f.hq})
	a, _ := f.enroll(f.hq, "pc-1")
	b, _ := f.enroll(f.hq, "pc-1")
	f.beat(a, "pc-1", nodeHex())
	f.beat(b, "pc-1", nodeHex())
	for _, id := range []*Device{a, b} {
		if dev, _ := devices.Lookup(f.ctx, f.db, admin, id.ID); dev.Replaced != nil || !dev.Agent.Online {
			t.Errorf("%s: %+v", id.ID, dev.Replaced)
		}
	}
}

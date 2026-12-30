package hyperv

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/cluster"
)

func TestClusterFacts(t *testing.T) {
	const group, vm = "g1", "v1"
	off, on := false, true
	read := func(node, peer string) *cluster.Status {
		return &cluster.Status{State: "ok", Name: "CL1", ID: "id-1", LocalNode: node, CauRunning: &off,
			Nodes: []cluster.Node{{Name: node, State: "up"}, {Name: peer, State: "up"}},
			Roles: []cluster.Role{{GroupID: group, VMID: vm, Name: "web", OwnerNode: "N1", State: "online"}}}
	}
	for _, c := range []struct {
		name string
		kind string
		edit func(a, b *cluster.Status)
		code string
	}{
		{"live", "live", func(*cluster.Status, *cluster.Status) {}, ""},
		{"quick of an offline role", "quick", func(a, _ *cluster.Status) { a.Roles[0].State = "offline" }, ""},
		{"live of an offline role", "live", func(a, _ *cluster.Status) { a.Roles[0].State = "offline" }, "vm_state"},
		{"quick of a role stopped as a whole", "quick", func(a, _ *cluster.Status) { a.Roles[0].State, a.Roles[0].Stopped = "offline", true }, CodeRoleStopped},
		{"live of a role stopped as a whole", "live", func(a, _ *cluster.Status) { a.Roles[0].State, a.Roles[0].Stopped = "offline", true }, CodeRoleStopped},
		{"quick of a failed role", "quick", func(a, _ *cluster.Status) { a.Roles[0].State = "failed" }, "vm_state"},
		{"another cluster", "live", func(_, b *cluster.Status) { b.Name = "CL2" }, CodeNotSameCluster},
		{"same name, other cluster", "live", func(_, b *cluster.Status) { b.ID = "id-2" }, CodeNotSameCluster},
		{"not clustered", "live", func(_, b *cluster.Status) { b.State = "not_clustered" }, CodeNotSameCluster},
		{"the same node twice", "live", func(_, b *cluster.Status) { b.LocalNode = "N1" }, CodeNotSameCluster},
		{"not in the other's node list", "live", func(a, _ *cluster.Status) { a.Nodes = a.Nodes[:1] }, CodeNotSameCluster},
		{"target paused", "live", func(a, _ *cluster.Status) { a.Nodes[1].State = "paused" }, CodeNodeNotUp},
		{"target says it is down", "live", func(_, b *cluster.Status) { b.Nodes[0].State = "down" }, CodeNodeNotUp},
		{"role owned by the other", "live", func(a, _ *cluster.Status) { a.Roles[0].OwnerNode = "N2" }, CodeRoleNotHere},
		{"role of another machine", "live", func(a, _ *cluster.Status) { a.Roles[0].VMID = "v2" }, CodeRoleNotHere},
		{"updating run", "live", func(_, b *cluster.Status) { b.CauRunning = &on }, CodeCAURunning},
		{"updating run unknown", "live", func(a, _ *cluster.Status) { a.CauRunning = nil }, CodeCAUUnknown},
	} {
		a, b := read("N1", "N2"), read("N2", "N1")
		c.edit(a, b)
		err := clusterFacts(a, b, group, vm, c.kind)
		got := ""
		if e, ok := apperr.As(err); ok {
			got = e.Code
		} else if err != nil {
			got = err.Error()
		}
		if got != c.code {
			t.Errorf("%s: %q, want %q", c.name, got, c.code)
		}
	}
}

func TestRequireEncryptedClusterMove(t *testing.T) {
	smb, compression, on, off := "smb", "compression", true, false
	ok := func() *cluster.Status { return &cluster.Status{MigrationPerformance: &smb, SMBEncryption: &on} }
	for _, c := range []struct {
		name  string
		kind  string
		edit  func(a, b *cluster.Status)
		taken bool
	}{
		{"both nodes encrypt", "live", func(*cluster.Status, *cluster.Status) {}, true},
		{"quick is never shown encrypted", "quick", func(*cluster.Status, *cluster.Status) {}, false},
		{"owner compresses", "live", func(a, _ *cluster.Status) { a.MigrationPerformance = &compression }, false},
		{"target does not require encryption", "live", func(_, b *cluster.Status) { b.SMBEncryption = &off }, false},
		{"owner does not require encryption", "live", func(a, _ *cluster.Status) { a.SMBEncryption = &off }, false},
		{"target does not say", "live", func(_, b *cluster.Status) { b.SMBEncryption = nil }, false},
		{"owner does not say how it sends", "live", func(a, _ *cluster.Status) { a.MigrationPerformance = nil }, false},
	} {
		a, b := ok(), ok()
		c.edit(a, b)
		err := requireEncryptedClusterMove(a, b, c.kind)
		if (err == nil) != c.taken {
			t.Errorf("%s: %v", c.name, err)
		}
		if e, is := apperr.As(err); err != nil && (!is || e.Code != CodeUnencryptedMigration) {
			t.Errorf("%s: %v", c.name, err)
		}
	}
}

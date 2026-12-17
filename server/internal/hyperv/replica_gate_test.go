package hyperv

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/replica"
)

// The server's lists of replica actions are the package's: every action of it that starts an operation is gated, only the two that replicate
// over Kerberos and HTTP read the organization's setting, and the three that name another host take it as a parameter.
func TestReplicaListsMatchThePackage(t *testing.T) {
	for _, a := range replica.Actions() {
		if got := isReplicaOperation(a.Name); got != (a.Operation != "") {
			t.Errorf("%s: gated %v, operation %q", a.Name, got, a.Operation)
		}
		wantOptIn := a.Name == "hyperv.replica_configure_host" || a.Name == "hyperv.replica_enable"
		if replicaNeedsOptIn(a.Name) != wantOptIn {
			t.Errorf("%s: opt-in %v", a.Name, replicaNeedsOptIn(a.Name))
		}
		peer := false
		for _, p := range a.Params {
			peer = peer || p.Name == "peerDeviceId"
		}
		if replicaTwoHost(a.Name) != peer {
			t.Errorf("%s: two hosts %v, peerDeviceId %v", a.Name, replicaTwoHost(a.Name), peer)
		}
	}
	for _, n := range []string{"hyperv.vm_create", "hyperv.op_resume", "hyperv.replica_status", "hyperv.replica_remove", "hyperv.replica_failover_test", ""} {
		if isReplicaOperation(n) {
			t.Errorf("%q is gated as a replica operation", n)
		}
	}
}

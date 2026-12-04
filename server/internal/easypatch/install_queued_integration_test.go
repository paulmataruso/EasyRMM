//go:build integration

package easypatch

import (
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// A device queued when it enrolled has no inventory yet: its install waits
// for the first one instead of failing (ADR-0096).
func TestQueuedInstallWaitsForTheFirstInventory(t *testing.T) {
	f := newInstall(t)
	f.exec(`INSERT INTO easypatch_installs (device_id, state, automatic) VALUES ($1, 'waiting', true)`, f.noInv)
	if f.beat(f.noInv, &agentproto.EasyPatchInstallStatus{}) != nil {
		t.Fatal("sent an install before the first inventory")
	}
	if r := f.install(f.noInv); r.state != InstallWaiting || r.attempts != 0 || r.errText != "" {
		t.Fatalf("a queued install failed or was claimed without an inventory: %+v", r)
	}
	f.report(f.noInv, "", nil)
	if f.beat(f.noInv, &agentproto.EasyPatchInstallStatus{}) == nil {
		t.Fatal("not sent once the inventory arrived")
	}
	if r := f.install(f.noInv); r.state != InstallSent || r.attempts != 1 {
		t.Fatalf("%+v", r)
	}
}

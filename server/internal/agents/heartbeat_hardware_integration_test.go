//go:build integration

package agents

import (
	"net/netip"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// A request for a hardware reading (ADR-0065, slice 7) rides on the device's
// next heartbeat answer, once.
func TestHeartbeatCarriesAHardwareReadRequestOnce(t *testing.T) {
	f := newUpdates(t, "build", "v1")
	d, _ := f.enroll(f.hq, "srv1")
	beat := func() *agentproto.HeartbeatResponse {
		t.Helper()
		resp, err := f.svc.Heartbeat(f.ctx, d, netip.MustParseAddr("192.0.2.10"), agentproto.HeartbeatRequest{
			Facts: agentproto.Facts{Hostname: "h", Platform: "linux", Arch: "amd64", AgentVersion: "v1"},
		})
		if err != nil {
			t.Fatal(err)
		}
		return resp
	}
	if beat().ReadHardware {
		t.Fatal("asked for a reading nobody wanted")
	}
	f.exec(`INSERT INTO device_hardware_read_requests (device_id, requested_at) VALUES ($1, now())`, d.ID)
	if !beat().ReadHardware {
		t.Fatal("the answer did not carry the request")
	}
	if beat().ReadHardware {
		t.Error("the answer carried it twice")
	}
	// A new request, after the wait, is carried again.
	f.exec(`UPDATE device_hardware_read_requests SET requested_at = now(), delivered_at = NULL WHERE device_id = $1`, d.ID)
	if !beat().ReadHardware {
		t.Error("the second request was not carried")
	}
}

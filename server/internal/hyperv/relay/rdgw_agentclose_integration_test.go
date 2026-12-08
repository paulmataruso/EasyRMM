//go:build integration

package relay

import (
	"testing"

	"github.com/coder/websocket"
)

// The real agent ends a relay it refused (pcb_mismatch, target_changed, not_rdp, ...) by closing its stream with the reason as the
// WebSocket close reason; it sends no control frame. The row records that reason, and only a reason of the contract. (Found by
// the FreeRDP end to end test: a mismatched pre-connection blob was recorded as agent_stream_closed.)
func TestAgentStreamCloseReasonIsRecorded(t *testing.T) {
	e := newEnv(t)
	for _, tc := range []struct{ send, want string }{
		{"pcb_mismatch", "pcb_mismatch"}, {"target_changed", "target_changed"}, {"not_rdp", "not_rdp"},
	} {
		t.Run(tc.send, func(t *testing.T) {
			o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
			_, ag := e.connect(e.admin, o)
			recvWithin(t, e.guacd.conns, "RDP")
			_ = ag.ws.Close(websocket.StatusNormalClosure, tc.send)
			if r := e.waitClosed(o.res.SessionID); r != tc.want {
				t.Errorf("reason %s, want %s", r, tc.want)
			}
		})
	}
	t.Run("a made-up reason is not recorded", func(t *testing.T) {
		o := e.open(e.admin, e.consoleIn(e.vm, e.admin))
		_, ag := e.connect(e.admin, o)
		recvWithin(t, e.guacd.conns, "RDP")
		_ = ag.ws.Close(websocket.StatusNormalClosure, "gibberish")
		if r := e.waitClosed(o.res.SessionID); r == "gibberish" {
			t.Error("the agent's own text became the row's reason")
		}
	})
}

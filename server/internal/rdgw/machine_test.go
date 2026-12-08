package rdgw

import (
	"testing"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

var allPackets = []Packet{
	HandshakeRequest{Major: 1, ExtAuth: 2}, TunnelCreate{Fields: 1}, TunnelAuth{}, ChannelCreate{Resources: []string{"a"}, Protocol: 3},
	Data{Payload: []byte{1}}, Keepalive{}, CloseChannel{}, CloseChannelResponse{},
}

func TestMachineTransitionMatrix(t *testing.T) {
	// want[state] lists the packets (by index in allPackets) accepted in that state and the state they lead to.
	type move struct {
		pkt  int
		next State
		act  Action
	}
	want := map[State][]move{
		StateUpgraded:   {{0, StateHandshaken, ActHandshake}, {5, StateUpgraded, ActKeepalive}},
		StateHandshaken: {{1, StateTunnel, ActTunnelCreate}, {5, StateHandshaken, ActKeepalive}},
		StateTunnel:     {{2, StateAuthorized, ActTunnelAuth}, {5, StateTunnel, ActKeepalive}, {6, StateClosing, ActClose}},
		StateAuthorized: {{3, StateOpen, ActChannelCreate}, {5, StateAuthorized, ActKeepalive}, {6, StateClosing, ActClose}},
		StateOpen:       {{4, StateOpen, ActData}, {5, StateOpen, ActKeepalive}, {6, StateClosing, ActClose}},
		StateClosing:    {{5, StateClosing, ActKeepalive}, {6, StateClosing, ActNone}, {7, StateClosing, ActCloseAck}},
	}
	for st := StateUpgraded; st <= StateClosing; st++ {
		for i, p := range allPackets {
			m := &Machine{state: st}
			act, err := m.Step(p)
			var exp *move
			for j := range want[st] {
				if want[st][j].pkt == i {
					exp = &want[st][j]
				}
			}
			switch {
			case exp == nil && err == nil:
				t.Errorf("%s accepted %T", st, p)
			case exp == nil && (m.State() != st || m.Violations() != 1):
				t.Errorf("%s: a refusal changed the state or was not counted", st)
			case exp != nil && (err != nil || m.State() != exp.next || act != exp.act):
				t.Errorf("%s + %T: act %v state %s err %v", st, p, act, m.State(), err)
			}
		}
	}
}

func TestMachineHappyPath(t *testing.T) {
	var m Machine
	for i, p := range []Packet{allPackets[0], allPackets[1], allPackets[2], allPackets[3], allPackets[4], allPackets[6], allPackets[7]} {
		if _, err := m.Step(p); err != nil {
			t.Fatalf("step %d: %v", i, err)
		}
	}
	if m.State() != StateClosing || m.Violations() != 0 {
		t.Fatalf("%s %d", m.State(), m.Violations())
	}
}

func TestStateNamesAreTheContracts(t *testing.T) {
	for i, n := range hvaccess.TunnelStates {
		if State(i).String() != n {
			t.Errorf("state %d is %q, contract %q", i, State(i), n)
		}
	}
	if State(99).String() != "invalid" {
		t.Error("invalid state")
	}
}

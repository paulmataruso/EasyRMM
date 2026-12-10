package rdgw

import "github.com/paulmataruso/easyrmm/internal/hvaccess"

// State is where one gateway connection is. A connection carries one tunnel and one channel; the states only move forward.
// The names are hvaccess.TunnelStates.
type State uint8

const (
	StateUpgraded State = iota
	StateHandshaken
	StateTunnel
	StateAuthorized
	StateOpen
	StateClosing
)

func (s State) String() string {
	if int(s) < len(hvaccess.TunnelStates) {
		return hvaccess.TunnelStates[s]
	}
	return "invalid"
}

// Action is what the connection must do for a packet the machine accepted.
type Action uint8

const (
	ActNone Action = iota
	ActHandshake
	ActTunnelCreate
	ActTunnelAuth
	ActChannelCreate
	ActData
	ActKeepalive
	ActClose    // the client asks to close: answer, then end
	ActCloseAck // the client answers our close
)

// Machine refuses out-of-order packets. It does no I/O and holds no secret, so it can be fuzzed with any packet sequence.
//
//	state       accepts                               then
//	upgraded    handshake                             handshaken
//	handshaken  tunnel create                         tunnel
//	tunnel      tunnel auth                           authorized
//	authorized  channel create                        open
//	open        data, close channel                   open, closing
//	closing     close channel (again), its response   closing
//	any         keepalive                             unchanged
//
// A close request is also accepted once a tunnel exists (tunnel, authorized): the client gives up before it opens a channel.
type Machine struct {
	state      State
	violations int
}

// State is the current state.
func (m *Machine) State() State { return m.state }

// Violations is how many packets were refused.
func (m *Machine) Violations() int { return m.violations }

// Step checks p against the current state and, if it is allowed, moves to the next state.
func (m *Machine) Step(p Packet) (Action, error) {
	act, next, ok := m.next(p)
	if !ok {
		m.violations++
		return ActNone, protoErr("%T is not allowed in state %s", p, m.state)
	}
	m.state = next
	return act, nil
}

func (m *Machine) next(p Packet) (Action, State, bool) {
	s := m.state
	switch p.(type) {
	case Keepalive:
		return ActKeepalive, s, true
	case HandshakeRequest:
		if s == StateUpgraded {
			return ActHandshake, StateHandshaken, true
		}
	case TunnelCreate:
		if s == StateHandshaken {
			return ActTunnelCreate, StateTunnel, true
		}
	case TunnelAuth:
		if s == StateTunnel {
			return ActTunnelAuth, StateAuthorized, true
		}
	case ChannelCreate:
		if s == StateAuthorized {
			return ActChannelCreate, StateOpen, true
		}
	case Data:
		if s == StateOpen {
			return ActData, s, true
		}
	case CloseChannel:
		switch {
		case s >= StateTunnel && s < StateClosing:
			return ActClose, StateClosing, true
		case s == StateClosing:
			return ActNone, s, true
		}
	case CloseChannelResponse:
		if s == StateClosing {
			return ActCloseAck, s, true
		}
	}
	return ActNone, s, false
}

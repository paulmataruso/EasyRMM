package hvrelay

import (
	"context"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// Native action names of the device's own Remote Desktop relay (ADR-0107). They live outside the Hyper-V module.
const (
	NativeRDPOpen  = hvaccess.ActionRemoteRDPRelayOpen
	NativeRDPClose = hvaccess.ActionRemoteRDPRelayClose
)

// loopbackAddr is the only address a device RDP relay ever dials.
const loopbackAddr = "127.0.0.1"

// RDPState is what the computer says about its own Remote Desktop listener.
type RDPState struct {
	Port   int  // the RDP-Tcp listening port
	Denied bool // fDenyTSConnections is set (or absent): Remote Desktop is off
}

// RDPView reads the computer's own Remote Desktop settings. It takes no argument: nothing from the server can name a port.
type RDPView interface {
	Read() (RDPState, error)
}

// OpenRDPHandler is the native handler of remote.rdp_relay_open. The parameters are decoded strictly, so a VM ID, an address or
// a port in them is refused before anything is read.
func (m *Manager) OpenRDPHandler() func(ctx context.Context, params []byte) string {
	return func(ctx context.Context, params []byte) string {
		var p hvaccess.RDPRelayOpenParams
		ok := decode(params, &p)
		defer p.Token.Zero()
		if !ok {
			return fail("bad_params")
		}
		res, port, ref := m.open(ctx, hvaccess.RelayOpenParams{Kind: hvaccess.KindDeviceRDP, SessionID: p.SessionID, StreamURL: p.StreamURL, Token: p.Token})
		if ref != nil {
			return fail(ref.Code)
		}
		return agentproto.NativeResult(ResultVersion, hvaccess.RDPRelayOpenResult{Ok: res.Ok, Port: port}, "", "")
	}
}

// CloseRDPHandler is the native handler of remote.rdp_relay_close. Only a device RDP relay can be ended through it.
func (m *Manager) CloseRDPHandler() func(ctx context.Context, params []byte) string {
	return func(_ context.Context, params []byte) string {
		var p hvaccess.RDPRelayCloseParams
		if !decode(params, &p) || !sessionPattern.MatchString(p.SessionID) {
			return fail("bad_params")
		}
		m.closeKind(p.SessionID, hvaccess.KindDeviceRDP, hvaccess.CloseOperatorEnded)
		return agentproto.NativeResult(ResultVersion, hvaccess.RDPRelayCloseResult{Ok: true}, "", "")
	}
}

// closeKind ends the relay only when it is of that kind.
func (m *Manager) closeKind(sessionID, kind, reason string) bool {
	m.mu.Lock()
	r := m.live[sessionID]
	m.mu.Unlock()
	if r == nil || r.kind != kind {
		return false
	}
	r.end(reason)
	return true
}

// openDevice reads the computer's own settings and returns the loopback port, or the refusal.
func (m *Manager) openDevice() (int, *Refusal) {
	if m.cfg.RDP == nil {
		return 0, refuse("rdp_off")
	}
	st, err := m.cfg.RDP.Read()
	if err != nil || st.Denied || !ValidPort(st.Port) {
		return 0, refuse("rdp_off")
	}
	return st.Port, nil
}

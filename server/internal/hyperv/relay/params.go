package relay

import (
	"encoding/json"
	"net/netip"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// agentStreamPath is the path of the server's agent stream for a session, as relay_open names it. It is relative: the agent
// dials its own server and checks only the path. The action's schema (winmod/hyperv/access) accepts exactly this form.
const agentStreamPath = "/api/agent/v1/hyperv/relay/"

// relayOpenParams is the parameter object of the host's relay_open action.
func relayOpenParams(id uuid.UUID, kind, vmID string, addr netip.Addr, port int, token string, tempAccount bool, hardSeconds int) json.RawMessage {
	b, _ := json.Marshal(struct {
		SessionID string `json:"sessionId"`
		Kind      string `json:"kind"`
		VMID      string `json:"vmId"`
		Address   string `json:"address,omitempty"`
		Port      int    `json:"port,omitempty"`
		StreamURL string `json:"streamUrl"`
		Token     string `json:"token"`
		// TempAccount asks the agent to make a temporary account for the session, valid for HardSeconds (the session's longest
		// life) and a margin.
		TempAccount bool `json:"tempAccount,omitempty"`
		HardSeconds int  `json:"hardSeconds,omitempty"`
	}{id.String(), kind, vmID, addrOrEmpty(addr), port, agentStreamPath + id.String(), token, tempAccount, hardSeconds})
	return b
}

// relayCloseParams is the parameter object of the host's relay_close action.
func relayCloseParams(id uuid.UUID) json.RawMessage {
	b, _ := json.Marshal(map[string]string{"sessionId": id.String()})
	return b
}

// rdpRelayOpenParams is the parameter object of the device RDP action remote.rdp_relay_open (ADR-0107): a session ID, the stream
// path and the token, and nothing else. The agent refuses a VM ID, an address or a port here, so none can be sent.
func rdpRelayOpenParams(id uuid.UUID, token string) json.RawMessage {
	b, _ := json.Marshal(struct {
		SessionID string `json:"sessionId"`
		StreamURL string `json:"streamUrl"`
		Token     string `json:"token"`
	}{id.String(), agentStreamPath + id.String(), token})
	return b
}

// jobActions are the job actions that start and end a relay for a kind of session: the Hyper-V module's for a console or a
// guest RDP, the device RDP's own for an installed device.
func jobActions(kind string) (open, closeAction string) {
	if kind == hvaccess.KindDeviceRDP {
		return hvaccess.ActionRemoteRDPRelayOpen, hvaccess.ActionRemoteRDPRelayClose
	}
	return hvaccess.ActionRelayOpen, hvaccess.ActionRelayClose
}

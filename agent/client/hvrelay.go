package client

import (
	"context"
	"net/http"

	"github.com/coder/websocket"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// hvRelayReadLimit is the largest binary message the server sends on a relay stream (its copy buffer is 64 KiB).
const hvRelayReadLimit = 256 << 10

// HVRelayStream opens the agent's end of a Hyper-V relay stream (ADR-0104): a signed GET on the session's agent path with the
// subprotocol easyrmm-hvrelay.v1 and the one-time token in a header, never in the URL. The address is the agent's own server
// configuration; the job names only the session.
func (c *Client) HVRelayStream(ctx context.Context, sessionID string, token []byte) (*websocket.Conn, error) {
	ws, _, err := c.dialSignedHeader(ctx, "/api/agent/v1/hyperv/relay/"+sessionID, hvaccess.SubprotocolAgent,
		http.Header{hvaccess.AgentTokenHeader: {string(token)}})
	if err != nil {
		return nil, err
	}
	ws.SetReadLimit(hvRelayReadLimit)
	return ws, nil
}

// ServerHost is the host name or address of the server this client talks to, without a port.
func (c *Client) ServerHost() string { return c.base.Hostname() }

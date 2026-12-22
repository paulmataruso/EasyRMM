// Package rdgw is the server side of the RD Gateway protocol ([MS-TSGU], HTTP transport over WebSocket) as far as the Remote
// Desktop client (mstsc, FreeRDP) needs it to open a session with a PAA token that opens one tunnel at a time (ADR-0107). It does not parse RDP, has
// no database and serves nothing else: what a token means is the Broker's business, and the bytes after the channel opens go
// to the relay through a Conn.
//
// One connection is one tunnel and one channel. The packets, in order, are handshake (PAA only), tunnel create (the PAA
// cookie), tunnel auth (the token is spent here, because only here is the client's name known), channel create (the broker
// is attached to the agent's stream), then DATA both ways, keepalives, and a close. Anything else, or anything out of order,
// ends the connection (Machine).
//
// A token opens one tunnel. After a lost connection it may open another, within bounds (Tickets); a second use while the first
// tunnel is live pings that tunnel's client before anything is given up.
//
// The package answers only while a token is outstanding or may reconnect (Broker.Armed): otherwise, and for every request it does not accept,
// it gives the same 404 with no body before any upgrade. It limits what an unauthenticated client can cost (Limits), reads the
// WebSocket as a stream with a per-message size limit that is 4 KiB until the channel opens, bounds every length before it
// allocates (codec.go), strips control and format characters from client text, and splits data for the client into packets
// of at most 65,535 bytes.
//
// # Departures from the plan, each deliberate
//
//   - The token is spent at tunnel auth, not at tunnel create (plan 6.4). Broker.Redeem takes the client name, which arrives in
//     tunnel auth. The cookie is checked for form at tunnel create (a bad one is answered there with no broker work); a
//     denial is answered in the tunnel auth response.
//   - The wire limit for the client name is 256 UTF-16 code units; 64 characters are kept. A Windows FQDN can be longer than
//     64 and refusing it would refuse a legitimate client; resource names keep the contract's 256.
//   - Unknown capability bits in tunnel create are ignored (capability negotiation is the client's offer); undefined bits in
//     every flags field are refused.
//   - The read limit is 4 KiB until the channel is answered, so a channel create is limited to what fits (about eight
//     maximum-length names); mstsc sends one.
//   - A per-key rate or concurrency refusal is 429, the server cap 503.
//   - The CLOSE_CHANNEL_RESPONSE the gateway sends is the specification's 12 bytes (2.2.10.23); the stock gateway the spike
//     recorded sends 20.
//   - The WebSocket pong is accepted by the WebSocket layer and does not reset the idle clock by itself; mstsc's once-a-minute
//     TSGU keepalive, which does, comes with it.
//
// Specification sections are cited from https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tsgu/ (read
// 2026-12-08): the packet structures 2.2.10.x, the flag enumerations 2.2.5.3.x, the return codes 2.2.6.1.
package rdgw

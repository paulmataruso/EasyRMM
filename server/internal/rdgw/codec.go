package rdgw

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"unicode"
	"unicode/utf16"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// This file is the packet codec for the subset of [MS-TSGU] that the Remote Desktop client uses over the HTTP transport
// (one packet per WebSocket message, or several packets in one stream; the codec reads a stream).
//
// Section numbers are [MS-TSGU] on Microsoft Learn (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tsgu/):
//
//	HTTP_PACKET_HEADER                 2.2.10.9    HTTP_BYTE_BLOB                     2.2.10.1
//	HTTP_HANDSHAKE_REQUEST_PACKET      2.2.10.10   HTTP_UNICODE_STRING                2.2.10.22
//	HTTP_HANDSHAKE_RESPONSE_PACKET     2.2.10.11   HTTP_TUNNEL_PACKET / _OPTIONAL     2.2.10.18, 2.2.10.19
//	HTTP_TUNNEL_RESPONSE / _OPTIONAL   2.2.10.20, 2.2.10.21   HTTP_TUNNEL_AUTH_PACKET 2.2.10.14, _OPTIONAL 2.2.10.15
//	HTTP_TUNNEL_AUTH_RESPONSE          2.2.10.16 (_OPTIONAL 2.2.10.17)
//	HTTP_CHANNEL_PACKET / _VARIABLE    2.2.10.2, 2.2.10.3
//	HTTP_CHANNEL_RESPONSE / _OPTIONAL  2.2.10.4, 2.2.10.5
//	HTTP_DATA_PACKET                   2.2.10.6    HTTP_KEEPALIVE_PACKET              2.2.10.8
//	HTTP_CLOSE_PACKET                  2.2.10.23   packet types 2.2.5.3.3, flags 2.2.5.3.1 to 2.2.5.3.9
//
// Everything a client sends is bounded before it is read into memory: the header's length is checked against the cap for
// that packet type and the caller's current cap, and every inner length is checked against the packet's own length.

// ErrProtocol is wrapped by every error the codec returns for bytes the gateway does not accept.
var ErrProtocol = errors.New("rdgw: protocol violation")

func protoErr(format string, a ...any) error {
	return fmt.Errorf("%w: %s", ErrProtocol, fmt.Sprintf(format, a...))
}

// Wire sizes. Every packet starts with the 8-byte header.
const (
	headerLen = 8

	handshakeRequestLen = headerLen + 6 // major, minor, clientVersion, extended auth
	tunnelCreateFixed   = headerLen + 8 // capsFlags, fieldsPresent, reserved
	tunnelAuthFixed     = headerLen + 4 // fieldsPresent, cbClientName
	channelCreateFixed  = headerLen + 6 // numResources, numAltResources, port, protocol
	closeLen            = headerLen + 4 // status code
	dataFixed           = headerLen + 2 // cbDataLen

	// MaxDataPayload is the largest payload one DATA packet holds: cbDataLen is 16 bits (2.2.10.6). It bounds what the gateway
	// accepts from a client.
	MaxDataPayload = hvaccess.NativeLimitDataChunkBytes
	// clientDataChunk is the largest payload the gateway puts in one DATA packet it SENDS. A packet is one WebSocket message,
	// and one of 65,535 bytes of payload is a message just over 64 KiB, which FreeRDP takes and mstsc appears not to (its
	// sessions opened, carried data and then dropped). rdpgw, a gateway mstsc is known to work with, reads the target into a
	// 4086-byte buffer (github.com/bolkedebruin/rdpgw, cmd/rdpgw/protocol/common.go, forward), so it never sends more.
	clientDataChunk = hvaccess.NativeLimitClientDataChunkBytes

	// A text field is counted in UTF-16 code units on the wire, one more than the limit for a terminating NUL.
	clientNameWireUnits = 256 // the contract keeps 64 characters of it; see the package doc on the departure
	resourceWireUnits   = hvaccess.NativeLimitResourceNameMax + 1
	sohMax              = 2048
	protocolTCP         = 3 // 2.2.10.2: the protocol field MUST be 3
)

// Wire maxima per packet type, used before anything is allocated.
const (
	tunnelCreateMax  = tunnelCreateFixed + 8 + 2 + hvaccess.NativeLimitPaaCookieBytesMax
	tunnelAuthMax    = tunnelAuthFixed + 2*clientNameWireUnits + 2 + sohMax
	channelCreateMax = channelCreateFixed +
		(hvaccess.NativeLimitResourceNamesMax+hvaccess.NativeLimitAlternatesMax)*(2+2*resourceWireUnits)
	dataMax = dataFixed + MaxDataPayload
)

// Packet is a decoded client packet.
type Packet interface{ packetType() uint16 }

// HandshakeRequest is 2.2.10.10.
type HandshakeRequest struct {
	Major, Minor  uint8
	ClientVersion uint16
	ExtAuth       uint16
}

// TunnelCreate is 2.2.10.18 with its optional part 2.2.10.19.
type TunnelCreate struct {
	Caps          uint32
	Fields        uint16
	ReauthContext uint64
	PAACookie     []byte
}

// TunnelAuth is 2.2.10.14. ClientName is cleaned (Cc and Cf stripped, at most 64 characters).
type TunnelAuth struct {
	Fields     uint16
	ClientName string
	SoH        []byte
}

// ChannelCreate is 2.2.10.2 and 2.2.10.3. The names are cleaned.
type ChannelCreate struct {
	Resources  []string
	Alternates []string
	Port       uint16
	Protocol   uint16
}

// Data is 2.2.10.6.
type Data struct{ Payload []byte }

// Keepalive is 2.2.10.8.
type Keepalive struct{}

// CloseChannel is a close request (type 0x10, 2.2.10.23).
type CloseChannel struct{ Status uint32 }

// CloseChannelResponse is the answer to a close (type 0x11, 2.2.10.23).
type CloseChannelResponse struct{ Status uint32 }

func (HandshakeRequest) packetType() uint16     { return uint16(hvaccess.PktTypeHandshakeRequest) }
func (TunnelCreate) packetType() uint16         { return uint16(hvaccess.PktTypeTunnelCreate) }
func (TunnelAuth) packetType() uint16           { return uint16(hvaccess.PktTypeTunnelAuth) }
func (ChannelCreate) packetType() uint16        { return uint16(hvaccess.PktTypeChannelCreate) }
func (Data) packetType() uint16                 { return uint16(hvaccess.PktTypeData) }
func (Keepalive) packetType() uint16            { return uint16(hvaccess.PktTypeKeepalive) }
func (CloseChannel) packetType() uint16         { return uint16(hvaccess.PktTypeCloseChannel) }
func (CloseChannelResponse) packetType() uint16 { return uint16(hvaccess.PktTypeCloseChannelResponse) }

// maxLen is the largest total length of a client packet of that type, and whether the type is one a client may send.
func maxLen(typ uint16) (uint32, bool) {
	switch uint32(typ) {
	case hvaccess.PktTypeHandshakeRequest:
		return handshakeRequestLen, true
	case hvaccess.PktTypeTunnelCreate:
		return tunnelCreateMax, true
	case hvaccess.PktTypeTunnelAuth:
		return tunnelAuthMax, true
	case hvaccess.PktTypeChannelCreate:
		return channelCreateMax, true
	case hvaccess.PktTypeData:
		return dataMax, true
	case hvaccess.PktTypeKeepalive:
		return headerLen, true
	case hvaccess.PktTypeCloseChannel, hvaccess.PktTypeCloseChannelResponse:
		return closeLen, true
	}
	return 0, false
}

// ReadPacket reads exactly one client packet from r. limit is the caller's cap on a packet's total length (the WebSocket
// read limit in force); a header that claims more is refused before any body is read or allocated.
func ReadPacket(r io.Reader, limit uint32) (Packet, error) {
	var h [headerLen]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return nil, err
	}
	typ := binary.LittleEndian.Uint16(h[0:2])
	if rsv := binary.LittleEndian.Uint16(h[2:4]); rsv != 0 {
		return nil, protoErr("reserved header bytes are %#x", rsv)
	}
	n := binary.LittleEndian.Uint32(h[4:8])
	max, ok := maxLen(typ)
	if !ok {
		return nil, protoErr("packet type %#x is not accepted", typ)
	}
	if n < headerLen || n > max || n > limit {
		return nil, protoErr("packet type %#x has length %d (allowed %d to %d)", typ, n, headerLen, min(max, limit))
	}
	body := make([]byte, n-headerLen)
	if _, err := io.ReadFull(r, body); err != nil {
		if errors.Is(err, io.EOF) {
			err = io.ErrUnexpectedEOF
		}
		return nil, err
	}
	return parse(typ, body)
}

// DecodePacket decodes one whole packet (header included) and refuses trailing bytes.
func DecodePacket(b []byte) (Packet, error) {
	if len(b) < headerLen {
		return nil, protoErr("short packet")
	}
	p, err := ReadPacket(bytesReader(b), uint32(len(b))) //nolint:gosec // a packet is at most 65,545 bytes here
	if err != nil {
		return nil, err
	}
	if n := binary.LittleEndian.Uint32(b[4:8]); int(n) != len(b) { //nolint:gosec // a 32-bit length compared as int
		return nil, protoErr("%d trailing bytes", len(b)-int(n))
	}
	return p, nil
}

type sliceReader struct{ b []byte }

func bytesReader(b []byte) io.Reader { return &sliceReader{b} }

func (s *sliceReader) Read(p []byte) (int, error) {
	if len(s.b) == 0 {
		return 0, io.EOF
	}
	n := copy(p, s.b)
	s.b = s.b[n:]
	return n, nil
}

// cursor reads a packet body; every method fails the packet if the body is too short.
type cursor struct {
	b   []byte
	err error
}

func (c *cursor) take(n int) []byte {
	if c.err != nil {
		return nil
	}
	if n < 0 || n > len(c.b) {
		c.err = protoErr("field runs past the end of the packet")
		return nil
	}
	v := c.b[:n]
	c.b = c.b[n:]
	return v
}

func (c *cursor) u8() uint8 {
	if v := c.take(1); v != nil {
		return v[0]
	}
	return 0
}

func (c *cursor) u16() uint16 {
	if v := c.take(2); v != nil {
		return binary.LittleEndian.Uint16(v)
	}
	return 0
}

func (c *cursor) u32() uint32 {
	if v := c.take(4); v != nil {
		return binary.LittleEndian.Uint32(v)
	}
	return 0
}

func (c *cursor) u64() uint64 {
	if v := c.take(8); v != nil {
		return binary.LittleEndian.Uint64(v)
	}
	return 0
}

// blob reads an HTTP_byte_BLOB (2.2.10.1): a 16-bit length and that many bytes, at most limit.
func (c *cursor) blob(limit int) []byte {
	n := int(c.u16())
	if c.err == nil && n > limit {
		c.err = protoErr("blob of %d bytes (limit %d)", n, limit)
		return nil
	}
	v := c.take(n)
	if v == nil {
		return nil
	}
	return append([]byte(nil), v...)
}

// text reads an HTTP_UNICODE_STRING (2.2.10.22): a 16-bit byte length and UTF-16LE. maxUnits bounds the wire size and keep
// bounds the stored result, after control and format characters are stripped.
func (c *cursor) text(maxUnits, keep int) string {
	n := int(c.u16())
	if c.err == nil && (n%2 != 0 || n/2 > maxUnits) {
		c.err = protoErr("text of %d bytes (limit %d code units, even)", n, maxUnits)
		return ""
	}
	v := c.take(n)
	if v == nil {
		return ""
	}
	return CleanText(v, keep)
}

func (c *cursor) end() {
	if c.err == nil && len(c.b) != 0 {
		c.err = protoErr("%d trailing bytes", len(c.b))
	}
}

// CleanText decodes UTF-16LE (an odd trailing byte is dropped), removes every Unicode Cc and Cf character (NUL, CR, LF,
// the bidirectional overrides and the like) and keeps at most keep characters. It is what every client string goes through
// before storage, audit or display.
func CleanText(b []byte, keep int) string {
	units := make([]uint16, 0, len(b)/2)
	for i := 0; i+1 < len(b); i += 2 {
		units = append(units, binary.LittleEndian.Uint16(b[i:]))
	}
	out := make([]rune, 0, len(units))
	for _, r := range utf16.Decode(units) {
		if unicode.In(r, unicode.Cc, unicode.Cf) {
			continue
		}
		if len(out) >= keep {
			break
		}
		out = append(out, r)
	}
	return string(out)
}

func parse(typ uint16, body []byte) (Packet, error) {
	c := &cursor{b: body}
	var p Packet
	switch uint32(typ) {
	case hvaccess.PktTypeHandshakeRequest:
		v := HandshakeRequest{Major: c.u8(), Minor: c.u8(), ClientVersion: c.u16(), ExtAuth: c.u16()}
		if c.err == nil && v.ExtAuth&^uint16(hvaccess.ExtAuthSmartcard|hvaccess.ExtAuthPaa|hvaccess.ExtAuthSspiNtlm) != 0 {
			c.err = protoErr("undefined extended authentication bits %#x", v.ExtAuth)
		}
		p = v
	case hvaccess.PktTypeTunnelCreate:
		v := TunnelCreate{Caps: c.u32(), Fields: c.u16()}
		if rsv := c.u16(); c.err == nil && rsv != 0 {
			c.err = protoErr("reserved bytes are %#x", rsv)
		}
		if c.err == nil && v.Fields&^uint16(hvaccess.TunnelFieldPaaCookie|hvaccess.TunnelFieldReauth) != 0 {
			c.err = protoErr("undefined tunnel fields %#x", v.Fields)
		}
		if v.Fields&uint16(hvaccess.TunnelFieldReauth) != 0 {
			v.ReauthContext = c.u64()
		}
		if v.Fields&uint16(hvaccess.TunnelFieldPaaCookie) != 0 {
			v.PAACookie = c.blob(hvaccess.NativeLimitPaaCookieBytesMax)
		}
		p = v
	case hvaccess.PktTypeTunnelAuth:
		v := TunnelAuth{Fields: c.u16()}
		if c.err == nil && v.Fields&^tunnelAuthFieldSoH != 0 {
			c.err = protoErr("undefined tunnel auth fields %#x", v.Fields)
		}
		v.ClientName = c.text(clientNameWireUnits, hvaccess.NativeLimitClientNameMax)
		if v.Fields&tunnelAuthFieldSoH != 0 {
			v.SoH = c.blob(sohMax)
		}
		p = v
	case hvaccess.PktTypeChannelCreate:
		nres, nalt := int(c.u8()), int(c.u8())
		v := ChannelCreate{Port: c.u16(), Protocol: c.u16()}
		if c.err == nil {
			switch {
			case nres < 1 || nres > hvaccess.NativeLimitResourceNamesMax:
				c.err = protoErr("%d resource names", nres)
			case nalt > hvaccess.NativeLimitAlternatesMax:
				c.err = protoErr("%d alternate names", nalt)
			case v.Protocol != protocolTCP:
				c.err = protoErr("channel protocol %d", v.Protocol)
			}
		}
		for i := 0; i < nres && c.err == nil; i++ {
			v.Resources = append(v.Resources, c.text(resourceWireUnits, hvaccess.NativeLimitResourceNameMax))
		}
		for i := 0; i < nalt && c.err == nil; i++ {
			v.Alternates = append(v.Alternates, c.text(resourceWireUnits, hvaccess.NativeLimitResourceNameMax))
		}
		p = v
	case hvaccess.PktTypeData:
		n := int(c.u16())
		v := Data{}
		if b := c.take(n); b != nil {
			v.Payload = append([]byte(nil), b...)
		}
		p = v
	case hvaccess.PktTypeKeepalive:
		p = Keepalive{}
	case hvaccess.PktTypeCloseChannel:
		p = CloseChannel{Status: c.u32()}
	case hvaccess.PktTypeCloseChannelResponse:
		p = CloseChannelResponse{Status: c.u32()}
	default:
		return nil, protoErr("packet type %#x is not accepted", typ)
	}
	c.end()
	if c.err != nil {
		return nil, c.err
	}
	return p, nil
}

// HTTP_TUNNEL_AUTH_FIELD_SOH (2.2.5.3.4): the statement of health follows the name. The gateway ignores its content.
const tunnelAuthFieldSoH = 0x1

// TokenFromCookie decodes the PAA cookie of a tunnel create: the token's text as UTF-16LE, with at most one terminating
// NUL (FreeRDP counts it, mstsc does not). Anything that is not exactly the form EasyRMM makes (the prefix and 43 URL-safe
// base64 characters, 49 in all) is refused with no further work, so nothing odd reaches the broker or the database.
func TokenFromCookie(b []byte) (string, error) {
	if len(b)%2 != 0 {
		return "", protoErr("cookie has an odd length")
	}
	if len(b) >= 2 && b[len(b)-2] == 0 && b[len(b)-1] == 0 {
		b = b[:len(b)-2]
	}
	if len(b) != 2*hvaccess.TokenChars {
		return "", protoErr("cookie is %d characters, not %d", len(b)/2, hvaccess.TokenChars)
	}
	out := make([]byte, 0, hvaccess.TokenChars)
	for i := 0; i < len(b); i += 2 {
		if b[i+1] != 0 || b[i] >= 0x80 {
			return "", protoErr("cookie holds a character outside the token alphabet")
		}
		out = append(out, b[i])
	}
	s := string(out)
	if s[:len(hvaccess.TokenPrefix)] != hvaccess.TokenPrefix {
		return "", protoErr("cookie has the wrong prefix")
	}
	for _, ch := range []byte(s[len(hvaccess.TokenPrefix):]) {
		switch {
		case ch >= 'A' && ch <= 'Z', ch >= 'a' && ch <= 'z', ch >= '0' && ch <= '9', ch == '-', ch == '_':
		default:
			return "", protoErr("cookie holds a character outside the token alphabet")
		}
	}
	return s, nil
}

// Server packets. Each returns the whole packet, header included.

func header(typ uint32, total int) []byte {
	b := make([]byte, total)
	binary.LittleEndian.PutUint16(b[0:2], uint16(typ))   //nolint:gosec // the packet types are constants under 0x12
	binary.LittleEndian.PutUint32(b[4:8], uint32(total)) //nolint:gosec // callers pass sizes under 65,546
	return b
}

// EncodeHandshakeResponse builds 2.2.10.11: errorCode, version 1.0, serverVersion 0 and the extended authentication on offer.
func EncodeHandshakeResponse(errCode uint32, ext uint16) []byte {
	b := header(hvaccess.PktTypeHandshakeResponse, headerLen+10)
	binary.LittleEndian.PutUint32(b[8:], errCode)
	b[12], b[13] = 1, 0
	binary.LittleEndian.PutUint16(b[16:], ext)
	return b
}

// Tunnel and channel numbers the gateway hands out; there is one of each per connection.
const (
	tunnelID  = 1
	channelID = 1
)

// EncodeTunnelResponse builds 2.2.10.20. On success it carries the tunnel ID and the negotiated capabilities
// (2.2.10.21); on failure only the status.
func EncodeTunnelResponse(status uint32, caps uint32) []byte {
	if status != 0 {
		b := header(hvaccess.PktTypeTunnelResponse, headerLen+10)
		binary.LittleEndian.PutUint32(b[10:], status)
		return b
	}
	b := header(hvaccess.PktTypeTunnelResponse, headerLen+18)
	binary.LittleEndian.PutUint16(b[14:], uint16(hvaccess.TunnelResponseFieldTunnelID|hvaccess.TunnelResponseFieldCaps))
	binary.LittleEndian.PutUint32(b[18:], tunnelID)
	binary.LittleEndian.PutUint32(b[22:], caps)
	return b
}

// EncodeTunnelAuthResponse builds 2.2.10.16 with the optional redirFlags and, when idle is non-nil, idleTimeout (2.2.10.17).
func EncodeTunnelAuthResponse(errCode uint32, redir uint32, idle *uint32) []byte {
	if errCode != 0 {
		b := header(hvaccess.PktTypeTunnelAuthResponse, headerLen+8)
		binary.LittleEndian.PutUint32(b[8:], errCode)
		return b
	}
	fields := hvaccess.AuthResponseFieldRedirFlags
	size := headerLen + 8 + 4
	if idle != nil {
		fields |= hvaccess.AuthResponseFieldIdleTimeout
		size += 4
	}
	b := header(hvaccess.PktTypeTunnelAuthResponse, size)
	binary.LittleEndian.PutUint16(b[12:], uint16(fields))
	binary.LittleEndian.PutUint32(b[16:], redir)
	if idle != nil {
		binary.LittleEndian.PutUint32(b[20:], *idle)
	}
	return b
}

// EncodeChannelResponse builds 2.2.10.4 with the channel ID of 2.2.10.5 and no UDP port or cookie.
func EncodeChannelResponse(errCode uint32) []byte {
	if errCode != 0 {
		b := header(hvaccess.PktTypeChannelResponse, headerLen+8)
		binary.LittleEndian.PutUint32(b[8:], errCode)
		return b
	}
	b := header(hvaccess.PktTypeChannelResponse, headerLen+12)
	binary.LittleEndian.PutUint16(b[12:], uint16(hvaccess.ChannelResponseFieldChannelID))
	binary.LittleEndian.PutUint32(b[16:], channelID)
	return b
}

// EncodeData builds one DATA packet. The payload must fit in 16 bits; callers use AppendData.
func EncodeData(p []byte) []byte {
	if len(p) > MaxDataPayload {
		panic("rdgw: DATA payload over 65535 bytes")
	}
	b := header(hvaccess.PktTypeData, dataFixed+len(p))
	binary.LittleEndian.PutUint16(b[8:], uint16(len(p))) //nolint:gosec // checked against MaxDataPayload above
	copy(b[dataFixed:], p)
	return b
}

// AppendData splits p into DATA packets of at most clientDataChunk bytes and returns them in order. Nothing is truncated:
// the agent's frames are up to 65,536 bytes and the length field wraps at 65,536.
func AppendData(dst [][]byte, p []byte) [][]byte {
	for len(p) > 0 {
		n := min(len(p), clientDataChunk)
		dst = append(dst, EncodeData(p[:n]))
		p = p[n:]
	}
	return dst
}

// EncodeKeepalive builds 2.2.10.8.
func EncodeKeepalive() []byte { return header(hvaccess.PktTypeKeepalive, headerLen) }

// EncodeClose builds a close request or its response (2.2.10.23).
func EncodeClose(response bool, status uint32) []byte {
	typ := hvaccess.PktTypeCloseChannel
	if response {
		typ = hvaccess.PktTypeCloseChannelResponse
	}
	b := header(typ, closeLen)
	binary.LittleEndian.PutUint32(b[8:], status)
	return b
}

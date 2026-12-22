package rdgw

import (
	"bytes"
	"encoding/binary"
	"errors"
	"io"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

func TestDecodeCapturedShapes(t *testing.T) {
	// The mstsc packets of the spike (M-1), rebuilt byte for byte.
	p, err := DecodePacket(cHandshake(2))
	if err != nil || p.(HandshakeRequest) != (HandshakeRequest{Major: 1, ExtAuth: 2}) {
		t.Fatalf("handshake: %v %+v", err, p)
	}
	p, err = DecodePacket(cTunnelCreate(0x3f, 1, cookieOf(testToken)))
	tc := p.(TunnelCreate)
	if err != nil || tc.Caps != 0x3f || tc.Fields != 1 || len(tc.PAACookie) != 98 {
		t.Fatalf("tunnel create: %v %+v", err, tc)
	}
	p, err = DecodePacket(cTunnelAuth("EASYRMM-W11.easyrmm-test.lab"))
	if err != nil || p.(TunnelAuth).ClientName != "EASYRMM-W11.easyrmm-test.lab" {
		t.Fatalf("tunnel auth: %v %+v", err, p)
	}
	p, err = DecodePacket(cChannelCreate(33389, "xrdp-spike01"))
	cc := p.(ChannelCreate)
	if err != nil || cc.Port != 33389 || cc.Protocol != 3 || len(cc.Resources) != 1 || cc.Resources[0] != "xrdp-spike01" {
		t.Fatalf("channel create: %v %+v", err, cc)
	}
	p, err = DecodePacket(cData([]byte{1, 2, 3}))
	if err != nil || !bytes.Equal(p.(Data).Payload, []byte{1, 2, 3}) {
		t.Fatalf("data: %v %+v", err, p)
	}
	for _, c := range []struct {
		b    []byte
		want Packet
	}{
		{cKeepalive(), Keepalive{}},
		{cClose(), CloseChannel{}},
		{cCloseResponse(), CloseChannelResponse{}},
	} {
		if p, err := DecodePacket(c.b); err != nil || p != c.want {
			t.Fatalf("%T: %v %+v", c.want, err, p)
		}
	}
}

func TestDecodeOptionalParts(t *testing.T) {
	// Reauth context and cookie together (2.2.10.19), and the statement of health after a tunnel auth name (2.2.5.3.4).
	p, err := DecodePacket(cTunnelCreate(0, 3, cookieOf(testToken)))
	if err != nil || len(p.(TunnelCreate).PAACookie) != 98 {
		t.Fatalf("reauth+cookie: %v %+v", err, p)
	}
	name := u16s("PC")
	soh := []byte{9, 9, 9}
	b := pkt(hvaccess.PktTypeTunnelAuth, le16(1), le16(uint16(len(name))), name, le16(3), soh)
	p, err = DecodePacket(b)
	if err != nil || p.(TunnelAuth).ClientName != "PC" || !bytes.Equal(p.(TunnelAuth).SoH, soh) {
		t.Fatalf("soh: %v %+v", err, p)
	}
	// Alternate resource names.
	b = pkt(hvaccess.PktTypeChannelCreate, []byte{1, 2}, le16(1), le16(3), utf16String("a", true), utf16String("b", false), utf16String("c", true))
	p, err = DecodePacket(b)
	if err != nil || len(p.(ChannelCreate).Alternates) != 2 {
		t.Fatalf("alternates: %v %+v", err, p)
	}
	// Unknown capability bits are not a refusal: capability negotiation is the client's offer.
	if _, err := DecodePacket(cTunnelCreate(0xFFFFFFFF, 1, cookieOf(testToken))); err != nil {
		t.Fatalf("caps: %v", err)
	}
}

func TestDecodeRefusals(t *testing.T) {
	good := cTunnelCreate(0x3f, 1, cookieOf(testToken))
	mut := func(b []byte, f func([]byte)) []byte {
		c := append([]byte(nil), b...)
		f(c)
		return c
	}
	long := strings.Repeat("a", hvaccess.NativeLimitResourceNameMax+2)
	cases := map[string][]byte{
		"reserved header":        mut(good, func(b []byte) { b[2] = 1 }),
		"unknown type":           pkt(0x99),
		"server-only type":       pkt(hvaccess.PktTypeTunnelResponse, make([]byte, 18)),
		"service message":        pkt(hvaccess.PktTypeServiceMessage),
		"reauth message":         pkt(hvaccess.PktTypeReauthMessage),
		"extended auth message":  pkt(hvaccess.PktTypeExtendedAuthMsg, make([]byte, 6)),
		"length under header":    mut(cKeepalive(), func(b []byte) { b[4] = 4 }),
		"length over type max":   mut(cKeepalive(), func(b []byte) { b[4] = 9 }),
		"handshake bad ext bits": cHandshake(0x8),
		"tunnel undefined field": cTunnelCreate(0, 4, nil),
		"tunnel reserved":        mut(good, func(b []byte) { b[14] = 1 }),
		"cookie too long":        cTunnelCreate(0, 1, make([]byte, hvaccess.NativeLimitPaaCookieBytesMax+2)),
		"cookie runs past end":   mut(good, func(b []byte) { binary.LittleEndian.PutUint16(b[16:], 0xFFFF) }),
		"trailing bytes":         append(mut(good, func(b []byte) { binary.LittleEndian.PutUint32(b[4:], uint32(len(b)+1)) }), 0),
		"auth undefined field":   pkt(hvaccess.PktTypeTunnelAuth, le16(2), le16(0)),
		"auth odd name":          pkt(hvaccess.PktTypeTunnelAuth, le16(0), le16(3), []byte{1, 0, 0}),
		"auth name too long":     pkt(hvaccess.PktTypeTunnelAuth, le16(0), le16(2*(clientNameWireUnits+1)), make([]byte, 2*(clientNameWireUnits+1))),
		"auth soh too long":      pkt(hvaccess.PktTypeTunnelAuth, le16(1), le16(0), le16(sohMax+1), make([]byte, sohMax+1)),
		"zero resources":         pkt(hvaccess.PktTypeChannelCreate, []byte{0, 0}, le16(1), le16(3)),
		"51 resources":           pkt(hvaccess.PktTypeChannelCreate, []byte{51, 0}, le16(1), le16(3)),
		"4 alternates":           pkt(hvaccess.PktTypeChannelCreate, []byte{1, 4}, le16(1), le16(3), utf16String("a", true)),
		"protocol not 3":         pkt(hvaccess.PktTypeChannelCreate, []byte{1, 0}, le16(1), le16(4), utf16String("a", true)),
		"resource too long":      pkt(hvaccess.PktTypeChannelCreate, []byte{1, 0}, le16(1), le16(3), utf16String(long, false)),
		"resource missing":       pkt(hvaccess.PktTypeChannelCreate, []byte{2, 0}, le16(1), le16(3), utf16String("a", true)),
		"data longer than cb":    pkt(hvaccess.PktTypeData, le16(5), []byte{1, 2}),
		"data shorter than cb":   pkt(hvaccess.PktTypeData, le16(1), []byte{1, 2}),
		"close short":            pkt(hvaccess.PktTypeCloseChannel, []byte{0, 0}),
	}
	for name, b := range cases {
		if _, err := DecodePacket(b); !errors.Is(err, ErrProtocol) {
			t.Errorf("%s: err = %v, want ErrProtocol", name, err)
		}
	}
}

// countReader fails the test if a refused header lets the codec read (and so allocate for) more than the header.
type countReader struct {
	r io.Reader
	n int
}

func (c *countReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.n += n
	return n, err
}

func TestReadPacketBoundsBeforeAllocating(t *testing.T) {
	for _, typ := range []uint32{
		hvaccess.PktTypeHandshakeRequest, hvaccess.PktTypeTunnelCreate, hvaccess.PktTypeTunnelAuth,
		hvaccess.PktTypeChannelCreate, hvaccess.PktTypeData, hvaccess.PktTypeKeepalive, hvaccess.PktTypeCloseChannel,
	} {
		h := header(typ, headerLen)
		binary.LittleEndian.PutUint32(h[4:], 0xFFFFFFFF)
		in := &countReader{r: io.MultiReader(bytes.NewReader(h), bytes.NewReader(make([]byte, 1<<20)))}
		if _, err := ReadPacket(in, 1<<30); !errors.Is(err, ErrProtocol) {
			t.Errorf("type %#x: err = %v", typ, err)
		}
		if in.n != headerLen {
			t.Errorf("type %#x: read %d bytes of a refused packet", typ, in.n)
		}
	}
	// The caller's cap (the WebSocket read limit in force) refuses what the type would allow.
	h := header(hvaccess.PktTypeData, dataMax)
	in := &countReader{r: io.MultiReader(bytes.NewReader(h), bytes.NewReader(make([]byte, dataMax)))}
	if _, err := ReadPacket(in, hvaccess.NativeLimitReadLimitBeforeAuthBytes); !errors.Is(err, ErrProtocol) || in.n != headerLen {
		t.Fatalf("pre-auth cap: err %v, read %d", err, in.n)
	}
}

func TestReadPacketStream(t *testing.T) {
	// Several packets in one stream, split across reads, as the codec must not rely on one packet per frame.
	var buf bytes.Buffer
	buf.Write(cHandshake(2))
	buf.Write(cKeepalive())
	buf.Write(cData([]byte("xyz")))
	r := io.Reader(iotestOneByte{&buf})
	for _, want := range []string{"rdgw.HandshakeRequest", "rdgw.Keepalive", "rdgw.Data"} {
		p, err := ReadPacket(r, 1<<20)
		if err != nil {
			t.Fatal(err)
		}
		if got := typeName(p); got != want {
			t.Fatalf("got %s want %s", got, want)
		}
	}
	if _, err := ReadPacket(r, 1<<20); !errors.Is(err, io.EOF) {
		t.Fatalf("end of stream: %v", err)
	}
	// A stream cut inside a packet is an unexpected EOF, not a clean end.
	if _, err := ReadPacket(bytes.NewReader(cData([]byte("abc"))[:11]), 1<<20); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("cut body: %v", err)
	}
	if _, err := ReadPacket(bytes.NewReader([]byte{1, 0, 0}), 1<<20); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("cut header: %v", err)
	}
}

type iotestOneByte struct{ r io.Reader }

func (o iotestOneByte) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	return o.r.Read(p[:1])
}

func typeName(p Packet) string {
	switch p.(type) {
	case HandshakeRequest:
		return "rdgw.HandshakeRequest"
	case Keepalive:
		return "rdgw.Keepalive"
	case Data:
		return "rdgw.Data"
	}
	return "other"
}

func TestMaxSizedPacketsAreAccepted(t *testing.T) {
	// The biggest legal packets fit their own caps (the limit table and the parser agree).
	d := cData(make([]byte, MaxDataPayload))
	if _, err := DecodePacket(d); err != nil || len(d) != dataMax {
		t.Fatalf("max data: %v len %d", err, len(d))
	}
	if dataMax > hvaccess.NativeLimitReadLimitOpenBytes {
		t.Fatalf("the open read limit %d is under the biggest DATA packet %d", hvaccess.NativeLimitReadLimitOpenBytes, dataMax)
	}
	names := make([]string, hvaccess.NativeLimitResourceNamesMax)
	for i := range names {
		names[i] = strings.Repeat("n", hvaccess.NativeLimitResourceNameMax)
	}
	cc := cChannelCreate(1, names...)
	if len(cc) > channelCreateMax {
		t.Fatalf("channel create %d over its cap %d", len(cc), channelCreateMax)
	}
	if _, err := DecodePacket(cc); err != nil {
		t.Fatalf("max channel create: %v", err)
	}
	tc := cTunnelCreate(0, 3, make([]byte, hvaccess.NativeLimitPaaCookieBytesMax))
	if len(tc) > tunnelCreateMax {
		t.Fatalf("tunnel create %d over its cap %d", len(tc), tunnelCreateMax)
	}
	if _, err := DecodePacket(tc); err != nil {
		t.Fatalf("max tunnel create: %v", err)
	}
}

func TestCleanText(t *testing.T) {
	cases := []struct{ name, in, want string }{
		{"plain", "HOST-1", "HOST-1"},
		{"nul and terminator", "a\x00b\x00", "ab"},
		{"cr lf", "a\r\nb", "ab"},
		{"right-to-left override", "gpj.\u202Eexe", "gpj.exe"},
		{"zero width joiner and space", "a\u200Db\u200Bc", "abc"},
		{"bell and escape", "a\a\x1bb", "ab"},
		{"c1 control", "a\u0085b", "ab"},
		{"surrogate pair kept", "a\U0001F600b", "a\U0001F600b"},
		{"non-latin kept", "Ünïcode-名前", "Ünïcode-名前"},
		{"bidi isolates", "a\u2066b\u2069", "ab"},
	}
	for _, c := range cases {
		if got := CleanText(u16s(c.in), 256); got != c.want {
			t.Errorf("%s: %q, want %q", c.name, got, c.want)
		}
	}
	if got := CleanText(u16s(strings.Repeat("x", 100)), 64); len(got) != 64 {
		t.Errorf("truncation kept %d", len(got))
	}
	if got := CleanText([]byte{0x61, 0x00, 0x62}, 10); got != "a" {
		t.Errorf("odd trailing byte: %q", got)
	}
	if got := CleanText([]byte{0x00, 0xD8, 0x61, 0x00}, 10); got != "�a" {
		t.Errorf("lone surrogate: %q", got)
	}
}

func TestClientTextIsCleanedInPackets(t *testing.T) {
	p, err := DecodePacket(cTunnelAuth("PC\u202E\r\nevil"))
	if err != nil || p.(TunnelAuth).ClientName != "PCevil" {
		t.Fatalf("%v %+v", err, p)
	}
	long := strings.Repeat("h", 200) // under the wire cap, over the 64 characters kept
	p, err = DecodePacket(cTunnelAuth(long))
	if err != nil || len(p.(TunnelAuth).ClientName) != hvaccess.NativeLimitClientNameMax {
		t.Fatalf("long client name: %v %d", err, len(p.(TunnelAuth).ClientName))
	}
	p, err = DecodePacket(cChannelCreate(1, "host\x00\n\u202Ename"))
	if err != nil || p.(ChannelCreate).Resources[0] != "hostname" {
		t.Fatalf("resource: %v %+v", err, p)
	}
}

func TestTokenFromCookie(t *testing.T) {
	ok, err := TokenFromCookie(cookieOf(testToken))
	if err != nil || ok != testToken {
		t.Fatalf("good token: %q %v", ok, err)
	}
	withNUL := append(cookieOf(testToken), 0, 0)
	if got, err := TokenFromCookie(withNUL); err != nil || got != testToken {
		t.Fatalf("counted NUL: %q %v", got, err)
	}
	alpha := testToken[len(hvaccess.TokenPrefix):]
	bad := map[string][]byte{
		"empty":            nil,
		"odd length":       append(cookieOf(testToken), 0),
		"one short":        cookieOf(testToken[:len(testToken)-1]),
		"one long":         cookieOf(testToken + "a"),
		"two NULs":         append(cookieOf(testToken), 0, 0, 0, 0),
		"inner NUL":        cookieOf(testToken[:10] + "\x00" + testToken[11:]),
		"wrong prefix":     cookieOf("ergw2_" + alpha),
		"no prefix":        cookieOf(strings.Repeat("a", hvaccess.TokenChars)),
		"plus":             cookieOf("ergw1_" + alpha[:42] + "+"),
		"slash":            cookieOf("ergw1_" + alpha[:42] + "/"),
		"equals":           cookieOf("ergw1_" + alpha[:42] + "="),
		"space":            cookieOf("ergw1_" + alpha[:42] + " "),
		"non-ascii":        cookieOf("ergw1_" + alpha[:42] + "é"),
		"high byte":        append(cookieOf(testToken[:48]), 'a', 1),
		"jwe like":         cookieOf(strings.Repeat("eyJhbGciOi.", 21)),
		"surrogate":        cookieOf("ergw1_" + alpha[:41] + "\U0001F600"),
		"utf-8 not utf-16": []byte(testToken),
	}
	for name, b := range bad {
		if _, err := TokenFromCookie(b); !errors.Is(err, ErrProtocol) {
			t.Errorf("%s: err = %v", name, err)
		}
	}
}

func TestServerPacketsMatchTheStockGateway(t *testing.T) {
	// The answers of the gateway the spike captured (M-1, F-1), which mstsc and FreeRDP accepted.
	hs := EncodeHandshakeResponse(0, 2)
	want := []byte{2, 0, 0, 0, 18, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 2, 0}
	if !bytes.Equal(hs, want) {
		t.Fatalf("handshake response % x", hs)
	}
	idle := uint32(0)
	ar := EncodeTunnelAuthResponse(0, 0x1f, &idle)
	want = []byte{7, 0, 0, 0, 24, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0x1f, 0, 0, 0, 0, 0, 0, 0}
	if !bytes.Equal(ar, want) {
		t.Fatalf("tunnel auth response % x", ar)
	}
	cr := EncodeChannelResponse(0)
	want = []byte{9, 0, 0, 0, 20, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0}
	if !bytes.Equal(cr, want) {
		t.Fatalf("channel response % x", cr)
	}
	tr := EncodeTunnelResponse(0, hvaccess.CapIdleTimeout)
	if len(tr) != 26 || tr[0] != 5 || binary.LittleEndian.Uint16(tr[14:]) != 3 || binary.LittleEndian.Uint32(tr[22:]) != 2 {
		t.Fatalf("tunnel response % x", tr)
	}
	if !bytes.Equal(EncodeKeepalive(), []byte{0xd, 0, 0, 0, 8, 0, 0, 0}) {
		t.Fatal("keepalive")
	}
	if !bytes.Equal(EncodeClose(true, 0), []byte{0x11, 0, 0, 0, 12, 0, 0, 0, 0, 0, 0, 0}) ||
		!bytes.Equal(EncodeClose(false, 0xA0), []byte{0x10, 0, 0, 0, 12, 0, 0, 0, 0xa0, 0, 0, 0}) {
		t.Fatal("close")
	}
	// Failures carry the status only.
	if f := EncodeTunnelResponse(hvaccess.EProxyCookieBadPacket, 0); len(f) != 18 || binary.LittleEndian.Uint32(f[10:]) != hvaccess.EProxyCookieBadPacket {
		t.Fatalf("tunnel failure % x", f)
	}
	if f := EncodeTunnelAuthResponse(0x800759F8, 0, nil); len(f) != 16 || binary.LittleEndian.Uint32(f[8:]) != 0x800759F8 {
		t.Fatalf("auth failure % x", f)
	}
	if f := EncodeChannelResponse(0x59DD); len(f) != 16 || binary.LittleEndian.Uint32(f[8:]) != 0x59DD {
		t.Fatalf("channel failure % x", f)
	}
	// Without the idle capability the idle timeout is left out.
	if r := EncodeTunnelAuthResponse(0, 0x40000000, nil); len(r) != 20 || binary.LittleEndian.Uint16(r[12:]) != 1 {
		t.Fatalf("no idle: % x", r)
	}
}

func TestAppendDataSplitsAndNeverTruncates(t *testing.T) {
	for _, n := range []int{0, 1, clientDataChunk, clientDataChunk + 1, 65534, 65535, 65536, 65537, 131070, 131071, 200000} {
		payload := make([]byte, n)
		for i := range payload {
			payload[i] = byte(i * 7)
		}
		var got []byte
		count := 0
		for _, b := range AppendData(nil, payload) {
			count++
			p := parseSrv(t, b)
			if uint32(p.typ) != hvaccess.PktTypeData {
				t.Fatal("not a DATA packet")
			}
			cb := int(binary.LittleEndian.Uint16(b[8:]))
			if cb != len(b)-dataFixed || cb == 0 || cb > clientDataChunk {
				t.Fatalf("n=%d: cbDataLen %d for a packet of %d bytes", n, cb, len(b))
			}
			got = append(got, b[dataFixed:]...)
		}
		wantCount := (n + clientDataChunk - 1) / clientDataChunk
		if count != wantCount || !bytes.Equal(got, payload) {
			t.Fatalf("n=%d: %d packets (want %d), payload equal %v", n, count, wantCount, bytes.Equal(got, payload))
		}
	}
	defer func() {
		if recover() == nil {
			t.Fatal("EncodeData accepted 65536 bytes")
		}
	}()
	EncodeData(make([]byte, 65536))
}

// TestEProxyValuesAgainstSpec pins the contract's E_PROXY values to [MS-TSGU] 2.2.6.1 "Common Return Codes"
// (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-tsgu/84cd92e4-592c-4219-95d8-18021ac654b0), read on
// 2026-12-08. The contract took them from rdpgw; every one matches the specification.
func TestEProxyValuesAgainstSpec(t *testing.T) {
	spec := []struct {
		name string
		got  uint32
		want uint32
	}{
		{"E_PROXY_INTERNALERROR", hvaccess.EProxyInternalError, 0x800759D8},
		{"E_PROXY_RAP_ACCESSDENIED", hvaccess.EProxyRapAccessDenied, 0x800759DA},
		{"E_PROXY_NAP_ACCESSDENIED", hvaccess.EProxyNapAccessDenied, 0x800759DB},
		{"E_PROXY_ALREADYDISCONNECTED", hvaccess.EProxyAlreadyDisconnected, 0x800759DF},
		{"E_PROXY_QUARANTINE_ACCESSDENIED", hvaccess.EProxyQuarantineAccessDenied, 0x800759ED},
		{"E_PROXY_NOCERTAVAILABLE", hvaccess.EProxyNoCertAvailable, 0x800759EE},
		{"E_PROXY_COOKIE_BADPACKET", hvaccess.EProxyCookieBadPacket, 0x800759F7},
		{"E_PROXY_COOKIE_AUTHENTICATION_ACCESS_DENIED", hvaccess.EProxyCookieAuthenticationAccessDenied, 0x800759F8},
		{"E_PROXY_UNSUPPORTED_AUTHENTICATION_METHOD", hvaccess.EProxyUnsupportedAuthenticationMethod, 0x800759F9},
		{"E_PROXY_CAPABILITYMISMATCH", hvaccess.EProxyCapabilityMismatch, 0x800759E9},
		{"HRESULT_CODE(E_PROXY_TS_CONNECTFAILED)", hvaccess.EProxyTsConnectFailed, 0x59DD},
		{"HRESULT_CODE(E_PROXY_MAXCONNECTIONSREACHED)", hvaccess.EProxyMaxConnectionsReached, 0x59E6},
		{"HRESULT_CODE(E_PROXY_NOTSUPPORTED)", hvaccess.EProxyNotSupported, 0x59E8},
		{"HRESULT_CODE(E_PROXY_SESSIONTIMEOUT)", hvaccess.EProxySessionTimeout, 0x59F6},
	}
	for _, s := range spec {
		if s.got != s.want {
			t.Errorf("%s: contract %#x, specification %#x", s.name, s.got, s.want)
		}
	}
	// Packet types (2.2.5.3.3), extended authentication (2.2.5.3.2), tunnel fields (2.2.5.3.6), redirection (2.2.5.3.7),
	// tunnel response fields (2.2.5.3.8), capabilities (2.2.5.3.9), channel response (2.2.5.3.1), auth response (2.2.5.3.5).
	pins := map[string][2]uint32{
		"handshake req": {hvaccess.PktTypeHandshakeRequest, 1}, "handshake resp": {hvaccess.PktTypeHandshakeResponse, 2},
		"ext auth msg": {hvaccess.PktTypeExtendedAuthMsg, 3}, "tunnel create": {hvaccess.PktTypeTunnelCreate, 4},
		"tunnel resp": {hvaccess.PktTypeTunnelResponse, 5}, "tunnel auth": {hvaccess.PktTypeTunnelAuth, 6},
		"tunnel auth resp": {hvaccess.PktTypeTunnelAuthResponse, 7}, "channel create": {hvaccess.PktTypeChannelCreate, 8},
		"channel resp": {hvaccess.PktTypeChannelResponse, 9}, "data": {hvaccess.PktTypeData, 0xA},
		"service msg": {hvaccess.PktTypeServiceMessage, 0xB}, "reauth msg": {hvaccess.PktTypeReauthMessage, 0xC},
		"keepalive": {hvaccess.PktTypeKeepalive, 0xD}, "close": {hvaccess.PktTypeCloseChannel, 0x10},
		"close resp": {hvaccess.PktTypeCloseChannelResponse, 0x11},
		"paa":        {hvaccess.ExtAuthPaa, 2}, "sc": {hvaccess.ExtAuthSmartcard, 1}, "ntlm": {hvaccess.ExtAuthSspiNtlm, 4},
		"paa cookie": {hvaccess.TunnelFieldPaaCookie, 1}, "reauth": {hvaccess.TunnelFieldReauth, 2},
		"redir all on": {hvaccess.RedirEnableAll, 0x80000000}, "redir all off": {hvaccess.RedirDisableAll, 0x40000000},
		"drive": {hvaccess.RedirDisableDrive, 1}, "printer": {hvaccess.RedirDisablePrinter, 2}, "port": {hvaccess.RedirDisablePort, 4},
		"clipboard": {hvaccess.RedirDisableClipboard, 8}, "pnp": {hvaccess.RedirDisablePnp, 0x10},
		"tunnel id": {hvaccess.TunnelResponseFieldTunnelID, 1}, "caps": {hvaccess.TunnelResponseFieldCaps, 2},
		"soh req": {hvaccess.TunnelResponseFieldSohReq, 4}, "consent": {hvaccess.TunnelResponseFieldConsentMsg, 0x10},
		"idle cap": {hvaccess.CapIdleTimeout, 2}, "channel id": {hvaccess.ChannelResponseFieldChannelID, 1},
		"redir field": {hvaccess.AuthResponseFieldRedirFlags, 1}, "idle field": {hvaccess.AuthResponseFieldIdleTimeout, 2},
	}
	for n, v := range pins {
		if v[0] != v[1] {
			t.Errorf("%s: contract %#x, specification %#x", n, v[0], v[1])
		}
	}
}

func TestDenialCodesCoverTheContract(t *testing.T) {
	known := map[uint32]bool{}
	for _, v := range []uint32{
		hvaccess.EProxyInternalError, hvaccess.EProxyRapAccessDenied, hvaccess.EProxyNapAccessDenied, hvaccess.EProxyAlreadyDisconnected,
		hvaccess.EProxyQuarantineAccessDenied, hvaccess.EProxyNoCertAvailable, hvaccess.EProxyCookieBadPacket,
		hvaccess.EProxyCookieAuthenticationAccessDenied, hvaccess.EProxyUnsupportedAuthenticationMethod,
		hvaccess.EProxyCapabilityMismatch, hvaccess.EProxyTsConnectFailed, hvaccess.EProxyMaxConnectionsReached,
		hvaccess.EProxyNotSupported, hvaccess.EProxySessionTimeout,
	} {
		known[v] = true
	}
	for _, d := range hvaccess.GatewayDenials {
		c := DenialCode(d.Code)
		if !known[c] || c == hvaccess.EProxyInternalError {
			t.Errorf("denial %q has code %#x, which is not a specific [MS-TSGU] code", d.Code, c)
		}
		if closeReasonFor(d.Code) == "" {
			t.Errorf("denial %q has no close reason", d.Code)
		}
	}
	if DenialCode("something new") != hvaccess.EProxyInternalError {
		t.Error("an unknown reason is an internal error")
	}
	// A denial that is also a close reason keeps its name; the rest end as a setup timeout.
	if closeReasonFor("rights_removed") != "rights_removed" || closeReasonFor("expired") != "setup_timeout" {
		t.Error("close reason mapping")
	}
}

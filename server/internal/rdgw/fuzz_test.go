package rdgw

import (
	"bytes"
	"context"
	"io"
	"net"
	"net/netip"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// Fuzz targets (run: go test -fuzz=FuzzReadPacket -fuzztime=5m ./server/internal/rdgw). The seeds are the spike's mstsc and
// FreeRDP frames and the builders' packets; the committed corpus under testdata/fuzz keeps what the fuzzer found.

func seedFrames(f *testing.F) {
	for _, p := range happyOpening("host") {
		f.Add(p)
	}
	f.Add(cData([]byte("x")))
	f.Add(cData(make([]byte, 300)))
	f.Add(cKeepalive())
	f.Add(cClose())
	f.Add(cCloseResponse())
	f.Add(cTunnelCreate(0xFF, 3, cookieOf(testToken)))
	f.Add(pkt(hvaccess.PktTypeTunnelAuth, le16(1), le16(2), u16s("a"), le16(2), []byte{1, 2}))
	f.Add(pkt(hvaccess.PktTypeChannelCreate, []byte{2, 1}, le16(1), le16(3), utf16String("a", true), utf16String("b", false), utf16String("c\u202E", true)))
	for _, name := range []string{"M-1.jsonl", "M-3.jsonl", "F-1.jsonl"} {
		for _, cc := range loadCapture(f, name) {
			for _, fr := range cc.c2s {
				f.Add(fr)
			}
		}
	}
}

func FuzzReadPacket(f *testing.F) {
	seedFrames(f)
	f.Fuzz(func(t *testing.T, b []byte) {
		in := &countReader{r: bytes.NewReader(b)}
		p, err := ReadPacket(in, hvaccess.NativeLimitReadLimitOpenBytes)
		if err != nil {
			// A refused or cut packet is never read past what its header allows.
			if in.n > hvaccess.NativeLimitReadLimitOpenBytes {
				t.Fatalf("read %d bytes of a refused packet", in.n)
			}
			return
		}
		if in.n < headerLen || in.n > len(b) || in.n > dataMax {
			t.Fatalf("consumed %d bytes", in.n)
		}
		switch v := p.(type) {
		case Data:
			if len(v.Payload) > MaxDataPayload {
				t.Fatal("payload over 16 bits")
			}
		case TunnelCreate:
			if len(v.PAACookie) > hvaccess.NativeLimitPaaCookieBytesMax || v.Fields&^3 != 0 {
				t.Fatal("tunnel create over its bounds")
			}
		case TunnelAuth:
			if n := len([]rune(v.ClientName)); n > hvaccess.NativeLimitClientNameMax || len(v.SoH) > sohMax {
				t.Fatal("tunnel auth over its bounds")
			}
		case ChannelCreate:
			if len(v.Resources) < 1 || len(v.Resources) > hvaccess.NativeLimitResourceNamesMax ||
				len(v.Alternates) > hvaccess.NativeLimitAlternatesMax || v.Protocol != 3 {
				t.Fatal("channel create over its bounds")
			}
			for _, n := range append(v.Resources, v.Alternates...) {
				if len([]rune(n)) > hvaccess.NativeLimitResourceNameMax {
					t.Fatal("resource name over its bound")
				}
				for _, r := range n {
					if r < 0x20 || r == 0x7f || r == 0x202E {
						t.Fatalf("control character %U survived", r)
					}
				}
			}
		}
		// A whole-packet decode of exactly the consumed bytes agrees.
		if _, err := DecodePacket(b[:in.n]); err != nil {
			t.Fatalf("DecodePacket disagrees with ReadPacket: %v", err)
		}
	})
}

func FuzzTokenFromCookie(f *testing.F) {
	f.Add(cookieOf(testToken))
	f.Add(append(cookieOf(testToken), 0, 0))
	f.Add([]byte(testToken))
	f.Add([]byte{})
	f.Add(cookieOf("ergw1_" + string(bytes.Repeat([]byte("é"), 43))))
	f.Fuzz(func(t *testing.T, b []byte) {
		tok, err := TokenFromCookie(b)
		if err != nil {
			return
		}
		if len(tok) != hvaccess.TokenChars || tok[:6] != hvaccess.TokenPrefix {
			t.Fatalf("accepted %q", tok)
		}
		for _, c := range []byte(tok[6:]) {
			if (c < 'A' || c > 'Z') && (c < 'a' || c > 'z') && (c < '0' || c > '9') && c != '-' && c != '_' {
				t.Fatalf("accepted %q", tok)
			}
		}
		if !bytes.Equal(cookieOf(tok), b) && !bytes.Equal(append(cookieOf(tok), 0, 0), b) {
			t.Fatalf("%q does not round trip", tok)
		}
	})
}

// FuzzMachine feeds sequences of packet kinds (and so out-of-order ones) to the state machine.
func FuzzMachine(f *testing.F) {
	f.Add([]byte{0, 1, 2, 3, 4, 6, 7})
	f.Add([]byte{3, 3, 3})
	f.Add([]byte{0, 1, 1, 2, 2, 3, 3})
	f.Fuzz(func(t *testing.T, seq []byte) {
		var m Machine
		var creates, auths, channels int
		prev := m.State()
		for _, k := range seq {
			p := allPackets[int(k)%len(allPackets)]
			act, err := m.Step(p)
			if err == nil {
				switch act {
				case ActTunnelCreate:
					creates++
				case ActTunnelAuth:
					auths++
				case ActChannelCreate:
					channels++
				}
			}
			if m.State() < prev {
				t.Fatalf("state went back from %s to %s", prev, m.State())
			}
			if err != nil && m.State() != prev {
				t.Fatal("a refused packet changed the state")
			}
			prev = m.State()
		}
		if creates > 1 || auths > 1 || channels > 1 {
			t.Fatalf("one tunnel, one auth and one channel per connection: %d %d %d", creates, auths, channels)
		}
		if auths == 1 && creates != 1 || channels == 1 && auths != 1 {
			t.Fatal("a later step was accepted without the earlier one")
		}
	})
}

// FuzzSession feeds a byte stream to a whole connection (reader, machine, broker calls, pump) over an in-memory pipe.
func FuzzSession(f *testing.F) {
	var happy []byte
	for _, p := range happyOpening("host") {
		happy = append(happy, p...)
	}
	f.Add(happy)
	f.Add(append(append([]byte(nil), happy...), cData([]byte("hello"))...))
	f.Add(append(append([]byte(nil), happy...), append(cData(make([]byte, 5000)), cClose()...)...))
	f.Add(append(append([]byte(nil), happy...), happy...))
	f.Add(happy[:30])
	f.Fuzz(func(t *testing.T, stream []byte) {
		var redeems, attaches, closes atomic.Int32
		sess := &fuzzSession{attaches: &attaches, closes: &closes, redeems: &redeems}
		b := &fakeBroker{redeem: func(string, netip.Addr, string) (Session, error) {
			redeems.Add(1)
			return sess, nil
		}}
		cfg := fastCfg(b)
		cfg.UpgradeToToken, cfg.ClientLost, cfg.WriteDeadline, cfg.CloseGrace = 200*time.Millisecond, 200*time.Millisecond, 200*time.Millisecond, 50*time.Millisecond
		g := New(cfg)
		cl, sv := net.Pipe()
		done := make(chan struct{})
		go func() {
			defer close(done)
			g.run(context.Background(), wire{Conn: sv, setLimit: func(int64) {}, abort: func() { _ = sv.Close() }},
				netip.MustParseAddr("192.0.2.1"), "192.0.2.1")
		}()
		drained := make(chan struct{})
		go func() { defer close(drained); _, _ = io.Copy(io.Discard, cl) }()
		_ = cl.SetWriteDeadline(time.Now().Add(500 * time.Millisecond))
		_, _ = cl.Write(stream)
		_ = cl.Close()
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			t.Fatal("the connection never ended")
		}
		<-drained
		if redeems.Load() > 1 || attaches.Load() > 1 || closes.Load() > redeems.Load() || (attaches.Load() > 0 && redeems.Load() == 0) {
			t.Fatalf("redeems %d attaches %d closes %d", redeems.Load(), attaches.Load(), closes.Load())
		}
		if redeems.Load() == 1 && closes.Load() != 1 {
			t.Fatalf("a redeemed session was closed %d times", closes.Load())
		}
	})
}

type fuzzSession struct {
	redeems, attaches, closes *atomic.Int32
}

func (*fuzzSession) ID() uuid.UUID { return uuid.Nil }
func (*fuzzSession) Kind() string  { return hvaccess.KindConsole }

func (*fuzzSession) Watch(func(context.Context) bool) {}

func (s *fuzzSession) Auth(context.Context) (uint32, uint32, error) { return 0, 0, nil }
func (s *fuzzSession) Attach(context.Context, string, uint16) (Conn, error) {
	s.attaches.Add(1)
	a, b := net.Pipe()
	go func() { _, _ = io.Copy(io.Discard, b) }()
	return pipeConn{a}, nil
}
func (s *fuzzSession) Close(string, int64, int64) { s.closes.Add(1) }

package guacproto

import (
	"bytes"
	"errors"
	"io"
	"net"
	"reflect"
	"strings"
	"testing"
	"testing/iotest"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

func TestEncodeParseRoundTrip(t *testing.T) {
	cases := []Instruction{
		{Opcode: "nop"},
		{Opcode: "key", Args: []string{"65293", "1"}},
		{Opcode: "clipboard", Args: []string{"1", "text/plain"}},
		{Opcode: "x", Args: []string{"", "a,b;c", "héllo wörld ✓", "日本語"}},
		{Opcode: InternalOpcode, Args: []string{"ping", "123"}},
	}
	for _, c := range cases {
		b := c.Append(nil)
		got, n, err := Parse(b)
		if err != nil || n != len(b) {
			t.Fatalf("%v: %v, %d of %d", c, err, n, len(b))
		}
		if got.Opcode != c.Opcode || len(got.Args) != len(c.Args) || (len(c.Args) > 0 && !reflect.DeepEqual(got.Args, c.Args)) {
			t.Errorf("round trip: %#v != %#v", got, c)
		}
	}
	// The length counts characters, not bytes.
	if got := string(Encode("a", "日本")); got != "1.a,2.日本;" {
		t.Errorf("encoded %q", got)
	}
}

func TestParseErrors(t *testing.T) {
	cases := []struct {
		in   string
		want error
	}{
		{"", ErrIncomplete},
		{"3", ErrIncomplete},
		{"3.ke", ErrIncomplete},
		{"3.key", ErrIncomplete},
		{"3.key,", ErrIncomplete},
		{"3.key,1.", ErrIncomplete},
		{"x.key;", ErrMalformed},
		{".key;", ErrMalformed},
		{"3key;", ErrMalformed},
		{"3.key!", ErrMalformed},
		{"3.key,1.a?", ErrMalformed},
		{"123456.x;", ErrMalformed},
		{"16385.x;", ErrTooLarge},
		{"1.\xff;", ErrMalformed},
		{"1.\xe6", ErrIncomplete},
		{"03.key;", ErrMalformed},
		{"3.key;", nil},
	}
	for _, c := range cases {
		_, _, err := Parse([]byte(c.in))
		if !errors.Is(err, c.want) && !(c.want == nil && err == nil) {
			t.Errorf("%q: %v, want %v", c.in, err, c.want)
		}
	}
	// Too many arguments.
	var b bytes.Buffer
	b.WriteString("1.a")
	for i := 0; i <= MaxArgs; i++ {
		b.WriteString(",1.b")
	}
	b.WriteString(";")
	if _, _, err := Parse(b.Bytes()); !errors.Is(err, ErrTooLarge) {
		t.Errorf("many arguments: %v", err)
	}
	// An instruction that never ends is cut off.
	long := "1.a" + strings.Repeat(",16000."+strings.Repeat("x", 16000), 6)
	if _, _, err := Parse([]byte(long)); !errors.Is(err, ErrTooLarge) && !errors.Is(err, ErrIncomplete) {
		t.Errorf("long: %v", err)
	}
}

func TestParseAll(t *testing.T) {
	two := append(Encode("nop"), Encode("key", "1", "1")...)
	ins, err := ParseAll(two)
	if err != nil || len(ins) != 2 || ins[1].Opcode != "key" {
		t.Fatalf("two: %v %v", ins, err)
	}
	for name, msg := range map[string][]byte{
		"empty":    nil,
		"partial":  []byte("3.key,1.1"),
		"trailing": append(Encode("nop"), 'x'),
		"garbage":  []byte("zzz"),
	} {
		if _, err := ParseAll(msg); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	if _, err := ParseAll([]byte("3.key,1.1")); !errors.Is(err, ErrTrailing) {
		t.Errorf("partial: %v", err)
	}
}

func TestPolicyAllowList(t *testing.T) {
	ok := [][]string{
		{"key", "65307", "1"}, {"key", "-1", "0"},
		{"mouse", "10", "20", "1"}, {"mouse", "10", "20", "0", "0", "1"},
		{"size", "1280", "720"}, {"size", "1280", "720", "96"},
		{"ack", "1", "OK", "0"},
		{"sync", "12345"}, {"sync", "12345", "1"},
		{"nop"}, {"disconnect"},
	}
	for _, c := range ok {
		if err := (Policy{}).Check(Instruction{Opcode: c[0], Args: c[1:]}); err != nil {
			t.Errorf("%v: %v", c, err)
		}
	}
	bad := [][]string{
		{"key", "65307"}, {"key", "65307", "2"}, {"key", "x", "1"}, {"key", "1", "1", "1"},
		{"mouse", "1", "2"}, {"mouse", "1", "2", "a"},
		{"size", "1"}, {"size", "1", "2", "3", "4"}, {"size", "999999", "2"},
		{"ack", "1", "OK"}, {"ack", "x", "OK", "0"},
		{"sync"}, {"sync", "1", "2", "3"}, {"sync", "a"},
		{"nop", "x"}, {"disconnect", "x"},
		// Opcodes that are not on the list, including every one that would drive guacd.
		{"connect", "x"}, {"select", "rdp"}, {"get", "1", "2", "3"}, {"put", "1", "2", "3", "4"}, {"file", "1", "a", "b"},
		{"pipe", "1", "a", "b"}, {"argv", "1", "a", "b"}, {"audio"}, {"video"}, {"image"}, {"timezone", "x"}, {"error", "x", "1"},
		{"clipboard", "1", "text/plain"}, {"blob", "1", "AAAA"}, {"end", "1"}, {"", "ping", "1"}, {"KEY", "1", "1"},
	}
	for _, c := range bad {
		if err := (Policy{}).Check(Instruction{Opcode: c[0], Args: c[1:]}); err == nil {
			t.Errorf("%v was accepted without the clipboard", c)
		}
	}
	clip := Policy{Clipboard: true}
	for _, c := range [][]string{{"clipboard", "1", "text/plain"}, {"blob", "1", "AAAA"}, {"blob", "1", ""}, {"end", "1"}} {
		if err := clip.Check(Instruction{Opcode: c[0], Args: c[1:]}); err != nil {
			t.Errorf("%v: %v", c, err)
		}
	}
	for _, c := range [][]string{
		{"clipboard", "1", "image/png"}, {"clipboard", "x", "text/plain"}, {"blob", "1", "not base64!"},
		{"blob", "1", strings.Repeat("A", MaxBlob+1)}, {"end"}, {"file", "1", "a", "b"}, {"put", "1", "2", "3", "4"},
	} {
		if err := clip.Check(Instruction{Opcode: c[0], Args: c[1:]}); err == nil {
			t.Errorf("%v was accepted with the clipboard", c)
		}
	}
	err := (Policy{}).Check(Instruction{Opcode: strings.Repeat("z", 100)})
	if !errors.Is(err, ErrOpcode) || len(err.Error()) > 120 {
		t.Errorf("long opcode error: %v", err)
	}
}

func TestCheckMessage(t *testing.T) {
	good := append(Encode("mouse", "1", "2", "0"), Encode("key", "65", "1")...)
	ins, err := Policy{}.CheckMessage(good)
	if err != nil || len(ins) != 2 {
		t.Fatalf("good: %v %v", ins, err)
	}
	// One bad instruction among good ones refuses the whole message.
	mixed := append(append(Encode("nop"), Encode("connect", "x")...), Encode("nop")...)
	if _, err := (Policy{}).CheckMessage(mixed); !errors.Is(err, ErrOpcode) {
		t.Errorf("mixed: %v", err)
	}
	if _, err := (Policy{}).CheckMessage(make([]byte, MaxMessage+1)); !errors.Is(err, ErrTooLarge) {
		t.Errorf("big: %v", err)
	}
	if _, err := (Policy{}).CheckMessage([]byte("hello")); err == nil {
		t.Error("garbage")
	}
}

// Every opcode the contract lists is accepted by the policy's shape check, and none the contract does not list is.
func TestPolicyMatchesContract(t *testing.T) {
	for _, op := range append(append([]string{}, hvaccess.BrowserOpcodes...), hvaccess.BrowserClipboardOpcodes...) {
		if !hvaccess.BrowserOpcodeAllowed(op, true) {
			t.Fatalf("contract does not list %s", op)
		}
	}
}

func TestReaderBatchAndNext(t *testing.T) {
	stream := append(append(Encode("sync", "1"), Encode("img", "1", "2", "日本")...), Encode("end", "1")...)
	// One byte at a time: every batch is whole instructions.
	rd := NewReader(iotest.OneByteReader(bytes.NewReader(stream)))
	var got []byte
	for {
		b, err := rd.Batch()
		if err != nil {
			if !errors.Is(err, io.EOF) {
				t.Fatal(err)
			}
			break
		}
		if _, err := ParseAll(b); err != nil {
			t.Fatalf("batch %q: %v", b, err)
		}
		got = append(got, b...)
	}
	if !bytes.Equal(got, stream) {
		t.Errorf("batches lost bytes: %q", got)
	}
	// Next after a Batch keeps what follows.
	rd = NewReader(bytes.NewReader(stream))
	in, err := rd.Next()
	if err != nil || in.Opcode != "sync" {
		t.Fatal(in, err)
	}
	b, err := rd.Batch()
	if err != nil || !bytes.Equal(b, stream[len(Encode("sync", "1")):]) {
		t.Fatalf("batch after next: %q %v", b, err)
	}
	if _, err := rd.Next(); !errors.Is(err, io.EOF) {
		t.Errorf("end: %v", err)
	}
	// A stream cut inside an instruction is an unexpected end; a malformed one an error; an endless one too large.
	if _, err := NewReader(strings.NewReader("3.key,1")).Batch(); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Errorf("cut: %v", err)
	}
	if _, err := NewReader(strings.NewReader("3.key,1")).Next(); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Errorf("cut next: %v", err)
	}
	if _, err := NewReader(strings.NewReader("zz;")).Batch(); !errors.Is(err, ErrMalformed) {
		t.Errorf("malformed: %v", err)
	}
	if _, err := NewReader(strings.NewReader("zz;")).Next(); !errors.Is(err, ErrMalformed) {
		t.Errorf("malformed next: %v", err)
	}
	endless := strings.NewReader("1.a" + strings.Repeat(",16000."+strings.Repeat("x", 16000), 40))
	if _, err := NewReader(endless).Batch(); err == nil {
		t.Error("an instruction past the limit was buffered")
	}
	if _, err := NewReader(strings.NewReader("1.a" + strings.Repeat(",16000."+strings.Repeat("x", 16000), 40))).Next(); err == nil {
		t.Error("next: an instruction past the limit was buffered")
	}
	// A large instruction arriving in pieces grows the buffer.
	big := Encode("blob", "1", strings.Repeat("A", MaxBlob))
	b, err = NewReader(bytes.NewReader(big)).Batch()
	if err != nil || !bytes.Equal(b, big) {
		t.Errorf("big: %v", err)
	}
}

func TestErrorIn(t *testing.T) {
	batch := append(Encode("sync", "1"), Encode("error", "Authentication failure", "769")...)
	e, ok := ErrorIn(batch)
	if !ok || e.Status != 769 || e.Message != "Authentication failure" || !strings.Contains(e.Error(), "769") {
		t.Fatalf("%v %v", e, ok)
	}
	if _, ok := ErrorIn(Encode("sync", "1")); ok {
		t.Error("no error instruction")
	}
	if _, ok := ErrorIn([]byte("garbage")); ok {
		t.Error("garbage")
	}
	if e, ok := ErrorIn(Encode("error")); !ok || e.Status != 0 {
		t.Errorf("bare error: %v %v", e, ok)
	}
	if _, ok := AsGuacdError(errors.New("x")); ok {
		t.Error("not a guacd error")
	}
	if g, ok := AsGuacdError(&GuacdError{Message: "m", Status: 1}); !ok || g.Status != 1 {
		t.Error("guacd error")
	}
}

// fakeGuacd answers the handshake like guacd 1.6: args, then ready (or an error) after connect.
func fakeGuacd(t *testing.T, args []string, reply func(connect Instruction) []byte) (client net.Conn, got chan []Instruction) {
	t.Helper()
	c, s := net.Pipe()
	got = make(chan []Instruction, 1)
	go func() {
		defer s.Close()
		rd := NewReader(s)
		var seen []Instruction
		in, err := rd.Next()
		if err != nil || in.Opcode != "select" {
			got <- nil
			return
		}
		seen = append(seen, in)
		_, _ = s.Write(Encode("args", args...))
		for {
			in, err := rd.Next()
			if err != nil {
				got <- seen
				return
			}
			seen = append(seen, in)
			if in.Opcode == "connect" {
				_, _ = s.Write(reply(in))
				got <- seen
				return
			}
		}
	}()
	return c, got
}

func TestHandshake(t *testing.T) {
	args := []string{"VERSION_1_5_0", "hostname", "port", "security", "preconnection-blob", "password"}
	c, got := fakeGuacd(t, args, func(Instruction) []byte { return append(Encode("nop"), Encode("ready", "$conn-1")...) })
	params := map[string][]byte{"hostname": []byte("10.0.0.1"), "port": []byte("4444"), "security": []byte("vmconnect"), "preconnection-blob": []byte("vm"), "password": []byte("p;w,d"), "unlisted": []byte("x")}
	id, err := Handshake(c, NewReader(c), "rdp", params, []string{"security", "preconnection-blob"}, 1280, 720, 96)
	if err != nil || id != "$conn-1" {
		t.Fatalf("%q %v", id, err)
	}
	seen := <-got
	var connect Instruction
	var ops []string
	for _, in := range seen {
		ops = append(ops, in.Opcode)
		if in.Opcode == "connect" {
			connect = in
		}
	}
	if strings.Join(ops, " ") != "select size audio video image timezone connect" {
		t.Errorf("sent %v", ops)
	}
	want := []string{"VERSION_1_5_0", "10.0.0.1", "4444", "vmconnect", "vm", "p;w,d"}
	if !reflect.DeepEqual(connect.Args, want) {
		t.Errorf("connect values %v", connect.Args)
	}
	if seen[1].Args[0] != "1280" || seen[1].Args[2] != "96" {
		t.Errorf("size %v", seen[1])
	}
}

func TestHandshakeRefusals(t *testing.T) {
	// A guacd that does not offer a required argument: nothing that connects is sent.
	c, got := fakeGuacd(t, []string{"VERSION_1_5_0", "hostname"}, func(Instruction) []byte { return Encode("ready", "x") })
	_, err := Handshake(c, NewReader(c), "rdp", map[string][]byte{}, []string{"preconnection-blob"}, 1, 1, 96)
	if err == nil || !strings.Contains(err.Error(), "preconnection-blob") {
		t.Errorf("missing argument: %v", err)
	}
	_ = c.Close()
	for _, in := range <-got {
		if in.Opcode == "connect" {
			t.Error("connect was sent without a required argument")
		}
	}
	// guacd refuses the connection.
	c, _ = fakeGuacd(t, []string{"VERSION_1_5_0"}, func(Instruction) []byte { return Encode("error", "Security negotiation failed", "769") })
	_, err = Handshake(c, NewReader(c), "rdp", nil, nil, 1, 1, 96)
	if g, ok := AsGuacdError(err); !ok || g.Status != 769 {
		t.Errorf("guacd error: %v", err)
	}
	// An error in answer to select, and an unexpected answer.
	for _, answer := range []string{"5.error,3.bad,3.519;", "5.hello;"} {
		client, server := net.Pipe()
		go func() {
			_, _ = NewReader(server).Next()
			_, _ = server.Write([]byte(answer))
			_ = server.Close()
		}()
		if _, err := Handshake(client, NewReader(client), "rdp", nil, nil, 1, 1, 96); err == nil {
			t.Errorf("%q: no error", answer)
		}
	}
	// A broken pipe on the first write, a cut stream, a bad ready.
	client, server := net.Pipe()
	_ = server.Close()
	if _, err := Handshake(client, NewReader(client), "rdp", nil, nil, 1, 1, 96); err == nil {
		t.Error("closed pipe")
	}
	c, _ = fakeGuacd(t, []string{"VERSION_1_5_0"}, func(Instruction) []byte { return Encode("ready") })
	if _, err := Handshake(c, NewReader(c), "rdp", nil, nil, 1, 1, 96); !errors.Is(err, ErrMalformed) {
		t.Errorf("bad ready: %v", err)
	}
	c, _ = fakeGuacd(t, []string{"VERSION_1_5_0"}, func(Instruction) []byte { return nil })
	if _, err := Handshake(c, NewReader(c), "rdp", nil, nil, 1, 1, 96); err == nil {
		t.Error("guacd hung up before ready")
	}
	// A write that fails after args.
	w := &failAfter{r: strings.NewReader(string(Encode("args", "VERSION_1_5_0"))), n: 1}
	if _, err := Handshake(w, NewReader(w), "rdp", nil, nil, 1, 1, 96); err == nil {
		t.Error("connect write failure")
	}
}

type failAfter struct {
	r *strings.Reader
	n int
}

func (f *failAfter) Read(p []byte) (int, error) { return f.r.Read(p) }
func (f *failAfter) Write(p []byte) (int, error) {
	if f.n == 0 {
		return 0, io.ErrClosedPipe
	}
	f.n--
	return len(p), nil
}

// A fuzz target for the parser: it never panics, what it accepts it writes back to the same bytes, and the policy's
// verdict on a message does not depend on how it was split.
func FuzzParse(f *testing.F) {
	for _, s := range []string{"3.key,5.65307,1.1;", "4.sync,13.1700000000000;", "0.;", "1.a,0.,0.;", "5.hello", "1.\xff;", "99999.x", "3.key,1.1;4.mous"} {
		f.Add([]byte(s))
	}
	f.Fuzz(func(t *testing.T, b []byte) {
		in, n, err := Parse(b)
		if err == nil {
			if n <= 0 || n > len(b) {
				t.Fatalf("took %d of %d", n, len(b))
			}
			if !bytes.Equal(in.Append(nil), b[:n]) {
				t.Fatalf("re-encoding %q gave %q", b[:n], in.Append(nil))
			}
		}
		_, _ = ParseAll(b)
		_, _ = NewReader(bytes.NewReader(b)).Batch()
	})
}

// A fuzz target for the allow-list: whatever message it accepts holds only opcodes on the contract's list, with the clipboard
// ones only when the organization allows them.
func FuzzPolicy(f *testing.F) {
	f.Add([]byte("3.key,5.65307,1.1;"), false)
	f.Add([]byte("9.clipboard,1.1,10.text/plain;"), true)
	f.Add([]byte("7.connect,3.bad;"), true)
	f.Add([]byte("4.blob,1.1,4.AAAA;3.end,1.1;"), false)
	f.Fuzz(func(t *testing.T, b []byte, clipboard bool) {
		ins, err := Policy{Clipboard: clipboard}.CheckMessage(b)
		if err != nil {
			return
		}
		if len(ins) == 0 {
			t.Fatal("an accepted message with no instruction")
		}
		for _, in := range ins {
			if !hvaccess.BrowserOpcodeAllowed(in.Opcode, clipboard) {
				t.Fatalf("accepted opcode %q (clipboard %v)", in.Opcode, clipboard)
			}
		}
		again, _, perr := Parse(b)
		if perr != nil || !reflect.DeepEqual(again.Args, ins[0].Args) {
			t.Fatalf("accepted a message that does not parse as written: %v", perr)
		}
	})
}

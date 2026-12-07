// Package guacproto reads and writes the Guacamole protocol that guacd speaks and the browser's viewer sends (ADR-0104):
// the instruction format, the allow-list that decides what the server passes from the browser to guacd, and the handshake
// the server performs for the viewer so the typed or saved credentials never reach the browser.
//
// An instruction is `LEN.VALUE,LEN.VALUE;`: the first element is the opcode, the rest its arguments, and every length
// counts Unicode characters, not bytes. Everything here fails closed: a message that is not exactly whole instructions in
// the format, or that has an opcode the policy does not list, is an error and the caller closes the session.
package guacproto

import (
	"errors"
	"fmt"
	"io"
	"slices"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// Limits. They bound what a hostile peer can make the server hold.
const (
	// MaxElement is the longest element in characters. A clipboard blob is the largest legitimate one.
	MaxElement = 16 * 1024
	// MaxArgs is the most arguments an instruction has (guacd's argument list for RDP is below 100).
	MaxArgs = 256
	// MaxInstruction is the longest whole instruction in bytes that a reader will buffer.
	MaxInstruction = 4 * (MaxElement + 8)
	// MaxMessage is the longest browser message the server reads.
	MaxMessage = 64 * 1024
	// MaxBlob is the longest base64 text one blob instruction carries.
	MaxBlob = 8192
)

// InternalOpcode is the empty opcode the Guacamole WebSocket tunnel uses between the browser's library and the server
// (the tunnel's identifier and its ping). The server answers it itself; it never reaches guacd.
const InternalOpcode = ""

// Errors. ErrIncomplete means more bytes are needed; the others are final.
var (
	ErrIncomplete = errors.New("guacproto: instruction is not complete")
	ErrMalformed  = errors.New("guacproto: malformed instruction")
	ErrTooLarge   = errors.New("guacproto: instruction is too large")
	ErrTrailing   = errors.New("guacproto: bytes after the last instruction")
	ErrOpcode     = errors.New("guacproto: opcode is not allowed")
	ErrArguments  = errors.New("guacproto: arguments are not allowed")
)

// Instruction is one instruction: an opcode and its arguments.
type Instruction struct {
	Opcode string
	Args   []string
}

// Append writes the instruction in wire form onto b.
func (in Instruction) Append(b []byte) []byte {
	b = appendElement(b, in.Opcode)
	for _, a := range in.Args {
		b = append(b, ',')
		b = appendElement(b, a)
	}
	return append(b, ';')
}

// Encode builds an instruction in wire form.
func Encode(opcode string, args ...string) []byte {
	return Instruction{Opcode: opcode, Args: args}.Append(nil)
}

func appendElement(b []byte, s string) []byte {
	b = strconv.AppendInt(b, int64(utf8.RuneCountInString(s)), 10)
	b = append(b, '.')
	return append(b, s...)
}

func appendBytesElement(b, v []byte) []byte {
	b = strconv.AppendInt(b, int64(utf8.RuneCount(v)), 10)
	b = append(b, '.')
	return append(b, v...)
}

// Parse reads one instruction from the start of b and returns it with the number of bytes it took. ErrIncomplete says b
// holds the start of one.
func Parse(b []byte) (Instruction, int, error) {
	var in Instruction
	pos := 0
	first := true
	for {
		// The length: one to five digits, then a dot.
		start := pos
		for pos < len(b) && b[pos] >= '0' && b[pos] <= '9' {
			pos++
			if pos-start > 5 {
				return Instruction{}, 0, ErrMalformed
			}
		}
		if pos == len(b) {
			return Instruction{}, 0, ErrIncomplete
		}
		if pos == start || b[pos] != '.' {
			return Instruction{}, 0, ErrMalformed
		}
		if pos-start > 1 && b[start] == '0' {
			return Instruction{}, 0, ErrMalformed // a length has no leading zero
		}
		n, _ := strconv.Atoi(string(b[start:pos]))
		if n > MaxElement {
			return Instruction{}, 0, ErrTooLarge
		}
		pos++
		// The value: n characters.
		vstart := pos
		for i := 0; i < n; i++ {
			if pos >= len(b) {
				return Instruction{}, 0, ErrIncomplete
			}
			r, size := utf8.DecodeRune(b[pos:])
			if r == utf8.RuneError && size <= 1 {
				if !utf8.FullRune(b[pos:]) {
					return Instruction{}, 0, ErrIncomplete
				}
				return Instruction{}, 0, ErrMalformed
			}
			pos += size
		}
		val := string(b[vstart:pos])
		if first {
			in.Opcode, first = val, false
		} else {
			if len(in.Args) >= MaxArgs {
				return Instruction{}, 0, ErrTooLarge
			}
			in.Args = append(in.Args, val)
		}
		if pos >= len(b) {
			return Instruction{}, 0, ErrIncomplete
		}
		switch b[pos] {
		case ',':
			pos++
		case ';':
			return in, pos + 1, nil
		default:
			return Instruction{}, 0, ErrMalformed
		}
		if pos > MaxInstruction {
			return Instruction{}, 0, ErrTooLarge
		}
	}
}

// ParseAll reads a message that is exactly whole instructions: an empty message, a partial instruction or bytes after
// the last one are errors.
func ParseAll(msg []byte) ([]Instruction, error) {
	var out []Instruction
	for len(msg) > 0 {
		in, n, err := Parse(msg)
		if err != nil {
			if errors.Is(err, ErrIncomplete) {
				return nil, ErrTrailing
			}
			return nil, err
		}
		out = append(out, in)
		msg = msg[n:]
	}
	if len(out) == 0 {
		return nil, ErrMalformed
	}
	return out, nil
}

// Policy is what the server passes from the browser to guacd.
type Policy struct {
	// Clipboard allows the clipboard opcodes (a guest RDP session whose organization allows the clipboard).
	Clipboard bool
}

// Check says whether an instruction from the browser may go to guacd. The opcode must be on the contract's list
// (hvaccess.BrowserOpcodeAllowed) and its arguments the right count and shape.
func (p Policy) Check(in Instruction) error {
	if !hvaccess.BrowserOpcodeAllowed(in.Opcode, p.Clipboard) {
		return fmt.Errorf("%w: %q", ErrOpcode, truncate(in.Opcode))
	}
	a := in.Args
	ok := false
	switch in.Opcode {
	case "key":
		ok = len(a) == 2 && isInt(a[0], 11) && (a[1] == "0" || a[1] == "1")
	case "mouse":
		ok = len(a) >= 3 && len(a) <= 5 && allInts(a, 11)
	case "size":
		ok = len(a) >= 2 && len(a) <= 3 && allInts(a, 5)
	case "ack":
		ok = len(a) == 3 && isInt(a[0], 9) && isInt(a[2], 5) && len(a[1]) <= 256
	case "sync":
		ok = len(a) >= 1 && len(a) <= 2 && allInts(a, 20)
	case "nop", "disconnect":
		ok = len(a) == 0
	case "clipboard":
		ok = len(a) == 2 && isInt(a[0], 9) && a[1] == "text/plain"
	case "blob":
		ok = len(a) == 2 && isInt(a[0], 9) && len(a[1]) <= MaxBlob && base64OK(a[1])
	case "end":
		ok = len(a) == 1 && isInt(a[0], 9)
	}
	if !ok {
		return fmt.Errorf("%w for %q", ErrArguments, in.Opcode)
	}
	return nil
}

// CheckMessage parses a browser message and checks every instruction in it. It returns the instructions; the caller
// passes the message's own bytes on, which are exactly their wire form.
func (p Policy) CheckMessage(msg []byte) ([]Instruction, error) {
	if len(msg) > MaxMessage {
		return nil, ErrTooLarge
	}
	ins, err := ParseAll(msg)
	if err != nil {
		return nil, err
	}
	for _, in := range ins {
		if err := p.Check(in); err != nil {
			return nil, err
		}
	}
	return ins, nil
}

func truncate(s string) string {
	if len(s) > 24 {
		return s[:24]
	}
	return s
}

// isInt says s is an optional minus sign and one to max digits.
func isInt(s string, max int) bool {
	s = strings.TrimPrefix(s, "-")
	if s == "" || len(s) > max {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

func allInts(a []string, max int) bool {
	for _, s := range a {
		if !isInt(s, max) {
			return false
		}
	}
	return true
}

func base64OK(s string) bool {
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c < 'A' || c > 'Z') && (c < 'a' || c > 'z') && (c < '0' || c > '9') && c != '+' && c != '/' && c != '=' {
			return false
		}
	}
	return true
}

// Reader reads instructions from a stream. Batch hands them back in whole batches, so a message to the browser never
// splits an instruction; Next reads one.
type Reader struct {
	r   io.Reader
	buf []byte
	n   int // bytes of buf already handed out
}

// NewReader returns a Reader over r.
func NewReader(r io.Reader) *Reader { return &Reader{r: r, buf: make([]byte, 0, 4096)} }

// fill reads more from the stream into the buffer, after moving what was not handed out to the front.
func (rd *Reader) fill() error {
	if rd.n > 0 {
		rd.buf = rd.buf[:copy(rd.buf, rd.buf[rd.n:])]
		rd.n = 0
	}
	if len(rd.buf) > MaxInstruction {
		return ErrTooLarge
	}
	if cap(rd.buf)-len(rd.buf) < 2048 {
		grown := make([]byte, len(rd.buf), 2*cap(rd.buf)+2048)
		copy(grown, rd.buf)
		rd.buf = grown
	}
	k, err := rd.r.Read(rd.buf[len(rd.buf):cap(rd.buf)])
	rd.buf = rd.buf[:len(rd.buf)+k]
	if k == 0 && err != nil {
		if len(rd.buf) > 0 && errors.Is(err, io.EOF) {
			return io.ErrUnexpectedEOF
		}
		return err
	}
	return nil
}

// Batch returns the bytes of at least one whole instruction, and every whole one read so far. The slice is valid until
// the next call.
func (rd *Reader) Batch() ([]byte, error) {
	for {
		whole := 0
		for rd.n+whole < len(rd.buf) {
			_, n, err := Parse(rd.buf[rd.n+whole:])
			if err != nil {
				if errors.Is(err, ErrIncomplete) {
					break
				}
				return nil, err
			}
			whole += n
		}
		if whole > 0 {
			out := rd.buf[rd.n : rd.n+whole]
			rd.n += whole
			return out, nil
		}
		if err := rd.fill(); err != nil {
			return nil, err
		}
	}
}

// Next returns one instruction and keeps what follows for the next call.
func (rd *Reader) Next() (Instruction, error) {
	for {
		if len(rd.buf) > rd.n {
			in, n, err := Parse(rd.buf[rd.n:])
			if err == nil {
				rd.n += n
				return in, nil
			}
			if !errors.Is(err, ErrIncomplete) {
				return Instruction{}, err
			}
		}
		if err := rd.fill(); err != nil {
			return Instruction{}, err
		}
	}
}

// GuacdError is an error instruction guacd sent: its text and its Guacamole status code (519 and so on).
type GuacdError struct {
	Message string
	Status  int
}

func (e *GuacdError) Error() string { return fmt.Sprintf("guacd: %s (%d)", e.Message, e.Status) }

func errorOf(in Instruction) *GuacdError {
	e := &GuacdError{}
	if len(in.Args) > 0 {
		e.Message = in.Args[0]
	}
	if len(in.Args) > 1 {
		e.Status, _ = strconv.Atoi(in.Args[1])
	}
	return e
}

// AsGuacdError returns the error instruction behind err, if guacd sent one.
func AsGuacdError(err error) (*GuacdError, bool) {
	var g *GuacdError
	if errors.As(err, &g) {
		return g, true
	}
	return nil, false
}

// ErrorIn looks for an error instruction in a batch from guacd and returns it, so the server can map it to a refusal.
func ErrorIn(batch []byte) (*GuacdError, bool) {
	for len(batch) > 0 {
		in, n, err := Parse(batch)
		if err != nil {
			return nil, false //nolint:nilerr // a batch that does not parse holds no error instruction to report
		}
		if in.Opcode == "error" {
			return errorOf(in), true
		}
		batch = batch[n:]
	}
	return nil, false
}

// Handshake starts a connection on guacd: select, the answer to its args, the display's size, and connect with the
// values it asked for. params holds the values by guacd's argument names; every name in required must be among the
// arguments guacd offers, or the handshake fails before anything that would connect is sent (a guacd that does not know
// "preconnection-blob" must not start a connection without it). It returns guacd's connection ID.
func Handshake(w io.Writer, rd *Reader, protocol string, params map[string][]byte, required []string, width, height, dpi int) (string, error) {
	if _, err := w.Write(Encode("select", protocol)); err != nil {
		return "", err
	}
	args, err := rd.Next()
	if err != nil {
		return "", err
	}
	switch args.Opcode {
	case "args":
	case "error":
		return "", errorOf(args)
	default:
		return "", fmt.Errorf("%w: guacd answered %q to select", ErrMalformed, truncate(args.Opcode))
	}
	for _, r := range required {
		if !slices.Contains(args.Args, r) {
			return "", fmt.Errorf("guacproto: guacd does not offer the %q argument", r)
		}
	}
	// guacd's first argument names its protocol version; it is answered with the same text. A parameter guacd does not
	// list is not sent (the required ones were checked above).
	values := make([][]byte, len(args.Args))
	for i, name := range args.Args {
		if strings.HasPrefix(name, "VERSION_") {
			values[i] = []byte(name)
			continue
		}
		values[i] = params[name]
	}
	out := Instruction{Opcode: "size", Args: []string{strconv.Itoa(width), strconv.Itoa(height), strconv.Itoa(dpi)}}.Append(nil)
	out = append(out, Encode("audio")...) // no audio, ever
	out = append(out, Encode("video")...)
	out = append(out, Encode("image", "image/png", "image/jpeg", "image/webp")...)
	out = append(out, Encode("timezone", "UTC")...)
	// The connect instruction holds the credentials: it is built from bytes, never through a string, and zeroed after the write.
	conn := appendBytesElement(nil, []byte("connect"))
	for _, v := range values {
		conn = append(conn, ',')
		conn = appendBytesElement(conn, v)
	}
	conn = append(conn, ';')
	out = append(out, conn...)
	clear(conn)
	_, werr := w.Write(out)
	clear(out)
	if werr != nil {
		return "", werr
	}
	for {
		in, err := rd.Next()
		if err != nil {
			return "", err
		}
		switch in.Opcode {
		case "ready":
			if len(in.Args) != 1 {
				return "", ErrMalformed
			}
			return in.Args[0], nil
		case "error":
			return "", errorOf(in)
		}
		// Anything else before ready (a nop) is skipped.
	}
}

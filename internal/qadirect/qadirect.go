// Package qadirect is the wire format of the Quick Assist "Direct" engine
// (ADR-0095), shared by the runner, the server's relay and the console's
// viewer (which has its own copy in TypeScript, kept in step by the tests of
// both).
//
// Every WebSocket message is binary: one type byte, then the payload. The
// relay checks only the type, the direction and the sizes; it never decodes
// pictures or input.
package qadirect

import (
	"encoding/binary"
	"errors"
	"fmt"
)

// Subprotocol is what the runner's and the viewer's WebSockets offer, so a
// later, incompatible format is refused instead of misread.
const Subprotocol = "easyrmm-qa-direct.v1"

// PathRunner is where the runner opens its stream (a signed GET, like the
// agent channel).
const PathRunner = "/api/agent/v1/qa/direct"

// Message types. 1 to 15 go from the runner to the viewer, 16 to 31 from the
// viewer to the runner.
const (
	TypeHello   byte = 1  // JSON Hello: first message of a runner
	TypeFrame   byte = 2  // binary: a rectangle of the picture
	TypeControl byte = 3  // JSON Control: the runner's state changed
	TypeInput   byte = 16 // JSON Input: one key or pointer event
	TypeViewer  byte = 17 // JSON ViewerControl: refresh, quality
)

// Limits. A frame is one rectangle; a full-HD tile in JPEG is far smaller.
const (
	MaxFrame    = 4 << 20
	MaxSmall    = 4 << 10
	maxEdge     = 16384
	frameHeader = 1 + 1 + 2*4 + 1 // type, monitor, x y w h, codec
)

// Codecs of a frame.
const (
	CodecJPEG byte = 0
)

// Direction is which end sent a message.
type Direction int

// The two ends.
const (
	FromRunner Direction = iota
	FromViewer
)

// Errors of Check.
var (
	ErrEmpty     = errors.New("qadirect: an empty message")
	ErrType      = errors.New("qadirect: a message type this end may not send")
	ErrTooBig    = errors.New("qadirect: a message over its size limit")
	ErrBadFrame  = errors.New("qadirect: a malformed frame")
	ErrBadStruct = errors.New("qadirect: a malformed message")
)

// Check says whether msg may travel from the given end. It is all the server
// reads of a message.
func Check(from Direction, msg []byte) error {
	if len(msg) == 0 {
		return ErrEmpty
	}
	t := msg[0]
	switch {
	case from == FromRunner && t == TypeFrame:
		if len(msg) > MaxFrame {
			return ErrTooBig
		}
		_, err := DecodeFrame(msg)
		return err
	case from == FromRunner && (t == TypeHello || t == TypeControl), from == FromViewer && (t == TypeInput || t == TypeViewer):
		if len(msg) > MaxSmall {
			return ErrTooBig
		}
		return nil
	}
	return ErrType
}

// Hello is what a runner says first: the screens it can send.
type Hello struct {
	Version  int       `json:"v"`
	Monitors []Monitor `json:"monitors"`
	// Input says the runner takes keyboard and pointer events.
	Input bool `json:"input"`
}

// Monitor is one screen, in the pixels of the desktop.
type Monitor struct {
	ID      int  `json:"id"`
	X       int  `json:"x"`
	Y       int  `json:"y"`
	W       int  `json:"w"`
	H       int  `json:"h"`
	Primary bool `json:"primary"`
}

// Control is a change of the runner's state.
type Control struct {
	// Secure says the computer shows a Windows security prompt or the lock
	// screen, which no ad-hoc engine can show or drive (ADR-0095).
	Secure bool `json:"secure"`
	// Paused says the user paused control from this computer.
	Paused bool `json:"paused"`
}

// ViewerControl is the viewer's request to the runner.
type ViewerControl struct {
	// Refresh asks for a whole new picture, as a viewer that just attached needs.
	Refresh bool `json:"refresh,omitempty"`
	// Pause says nobody is viewing: the runner stops capturing until a Refresh.
	Pause bool `json:"pause,omitempty"`
	// Quality is the JPEG quality, 20 to 90; zero leaves it as it is.
	Quality int `json:"quality,omitempty"`
}

// Input kinds.
const (
	InputMove    = "mv"
	InputDown    = "md"
	InputUp      = "mu"
	InputWheel   = "wh"
	InputKeyDown = "kd"
	InputKeyUp   = "ku"
)

// Input is one event. Pointer events use X and Y in the pixels of monitor
// Monitor; keys use Code, the browser's physical key name ("KeyA").
type Input struct {
	Type    string `json:"t"`
	Monitor int    `json:"m,omitempty"`
	X       int    `json:"x,omitempty"`
	Y       int    `json:"y,omitempty"`
	Button  int    `json:"b,omitempty"` // 0 left, 1 middle, 2 right
	DX      int    `json:"dx,omitempty"`
	DY      int    `json:"dy,omitempty"`
	Code    string `json:"code,omitempty"`
	// Char is a typed character for a key the runner has no code for.
	Char string `json:"ch,omitempty"`
}

// Frame is a rectangle of one monitor's picture.
type Frame struct {
	Monitor    byte
	X, Y, W, H uint16
	Codec      byte
	Data       []byte
}

// EncodeFrame is the message for a frame.
func EncodeFrame(f Frame) []byte {
	b := make([]byte, frameHeader, frameHeader+len(f.Data))
	b[0], b[1] = TypeFrame, f.Monitor
	binary.BigEndian.PutUint16(b[2:], f.X)
	binary.BigEndian.PutUint16(b[4:], f.Y)
	binary.BigEndian.PutUint16(b[6:], f.W)
	binary.BigEndian.PutUint16(b[8:], f.H)
	b[10] = f.Codec
	return append(b, f.Data...)
}

// DecodeFrame reads a frame message, checking its shape.
func DecodeFrame(msg []byte) (Frame, error) {
	if len(msg) <= frameHeader || msg[0] != TypeFrame {
		return Frame{}, ErrBadFrame
	}
	f := Frame{Monitor: msg[1], X: binary.BigEndian.Uint16(msg[2:]), Y: binary.BigEndian.Uint16(msg[4:]),
		W: binary.BigEndian.Uint16(msg[6:]), H: binary.BigEndian.Uint16(msg[8:]), Codec: msg[10], Data: msg[frameHeader:]}
	if f.W == 0 || f.H == 0 || int(f.W) > maxEdge || int(f.H) > maxEdge || int(f.X)+int(f.W) > maxEdge || int(f.Y)+int(f.H) > maxEdge {
		return Frame{}, fmt.Errorf("%w: a rectangle of %dx%d at %d,%d", ErrBadFrame, f.W, f.H, f.X, f.Y)
	}
	if f.Codec != CodecJPEG {
		return Frame{}, fmt.Errorf("%w: codec %d", ErrBadFrame, f.Codec)
	}
	return f, nil
}

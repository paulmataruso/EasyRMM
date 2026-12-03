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
	"unicode/utf8"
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
	TypeCursor  byte = 4  // JSON Cursor: the pointer's shape changed
	TypeClip    byte = 5  // UTF-8 text: what the user's clipboard now holds
	TypeFileAck byte = 6  // JSON FileStatus: how a file the technician sent went
	TypeInput   byte = 16 // JSON Input: one key or pointer event
	TypeViewer  byte = 17 // JSON ViewerControl: refresh, quality, screen, engine
	TypeClipSet byte = 18 // UTF-8 text: put this on the user's clipboard
	TypeFile    byte = 19 // a file the technician sends: see the File* operations
)

// Limits. A frame is one rectangle; a full-HD tile in JPEG is far smaller.
const (
	MaxFrame = 4 << 20
	MaxSmall = 4 << 10
	// MaxClip is the most text one clipboard message carries.
	MaxClip = 256 << 10
	// MaxChunk is the most data one file chunk carries.
	MaxChunk = 64 << 10
	// MaxFileSize, MaxSessionFiles and MaxSessionBytes are the ceilings on the
	// files one session may send: the relay and the runner both enforce them.
	MaxFileSize     = 100 << 20
	MaxSessionFiles = 50
	MaxSessionBytes = 500 << 20
	maxEdge         = 16384
	frameHeader     = 1 + 1 + 2*4 + 1 // type, monitor, x y w h, codec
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
	case from == FromRunner && (t == TypeHello || t == TypeControl || t == TypeCursor || t == TypeFileAck), from == FromViewer && (t == TypeInput || t == TypeViewer):
		if len(msg) > MaxSmall {
			return ErrTooBig
		}
		return nil
	case from == FromRunner && t == TypeClip, from == FromViewer && t == TypeClipSet:
		if len(msg) > MaxClip+1 {
			return ErrTooBig
		}
		if !utf8.Valid(msg[1:]) {
			return ErrBadStruct
		}
		return nil
	case from == FromViewer && t == TypeFile:
		return checkFile(msg)
	}
	return ErrType
}

// Hello is what a runner says first: the screens it can send.
type Hello struct {
	Version  int       `json:"v"`
	Monitors []Monitor `json:"monitors"`
	// Input says the runner takes keyboard and pointer events.
	Input bool `json:"input"`
	// Clipboard and Files say what this runner can do; Control says what the
	// user allows right now.
	Clipboard bool `json:"clipboard,omitempty"`
	Files     bool `json:"files,omitempty"`
	// Engines are the other engines this runner could switch the session to.
	Engines []string `json:"engines,omitempty"`
}

// Monitor is one screen, in the pixels of the desktop.
type Monitor struct {
	ID      int  `json:"id"`
	X       int  `json:"x"`
	Y       int  `json:"y"`
	W       int  `json:"w"`
	H       int  `json:"h"`
	Primary bool `json:"primary"`
	// Scale is the screen's display scaling in percent (100, 125, 150 ...);
	// the picture is in physical pixels whatever it is.
	Scale int `json:"scale,omitempty"`
}

// Control is a change of the runner's state.
type Control struct {
	// Secure says the computer shows a Windows security prompt or the lock
	// screen, which no ad-hoc engine can show or drive (ADR-0095).
	Secure bool `json:"secure"`
	// Paused says the user paused control from this computer: no input is
	// taken until the user resumes.
	Paused bool `json:"paused"`
	// Clipboard and Files say whether the user allows the technician to use
	// them right now.
	Clipboard bool `json:"clipboard"`
	Files     bool `json:"files"`
}

// Cursor is the pointer's shape as a CSS cursor name, which the viewer sets
// on its canvas.
type Cursor struct {
	Shape string `json:"shape"`
}

// CursorShapes are the shapes a runner may name.
var CursorShapes = map[string]bool{
	"default": true, "text": true, "pointer": true, "wait": true, "progress": true, "crosshair": true, "move": true,
	"not-allowed": true, "help": true, "ns-resize": true, "ew-resize": true, "nesw-resize": true, "nwse-resize": true,
}

// File operations: the byte after the type of a TypeFile message.
const (
	FileBegin byte = 1 // JSON FileBegin
	FileChunk byte = 2 // 4 bytes id, then data
	FileEnd   byte = 3 // 4 bytes id
	FileAbort byte = 4 // 4 bytes id
)

// FileStart starts a file the technician sends to the user's computer.
type FileStart struct {
	ID   uint32 `json:"id"`
	Name string `json:"name"`
	Size int64  `json:"size"`
}

// FileStatus is the runner's answer about a file. State is "saved", "refused"
// or "failed"; Path is where it was put, for the user to find.
type FileStatus struct {
	ID     uint32 `json:"id"`
	State  string `json:"state"`
	Detail string `json:"detail,omitempty"`
	Path   string `json:"path,omitempty"`
}

// ViewerControl is the viewer's request to the runner.
type ViewerControl struct {
	// Refresh asks for a whole new picture, as a viewer that just attached needs.
	Refresh bool `json:"refresh,omitempty"`
	// Pause says nobody is viewing: the runner stops capturing until a Refresh.
	Pause bool `json:"pause,omitempty"`
	// Quality is the JPEG quality, 20 to 90; zero leaves it as it is.
	Quality int `json:"quality,omitempty"`
	// Monitor chooses the one screen the runner sends (its index in Hello);
	// absent leaves the choice as it is, and until one is made all screens
	// are sent.
	Monitor *int `json:"monitor,omitempty"`
	// ClipGet asks for what the user's clipboard holds, once. The runner
	// answers only while the user allows the clipboard; it never sends the
	// clipboard unasked.
	ClipGet bool `json:"clipGet,omitempty"`
	// Switch asks the runner to end this engine and continue the session with
	// the named one ("meshagent").
	Switch string `json:"switch,omitempty"`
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

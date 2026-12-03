//go:build windows

package direct

import (
	"errors"
	"sync"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

var procSendInput = user32.NewProc("SendInput")
var procGetSystemMetrics = user32.NewProc("GetSystemMetrics")

const (
	inputMouse    = 0
	inputKeyboard = 1

	mouseMove       = 0x0001
	mouseLeftDown   = 0x0002
	mouseLeftUp     = 0x0004
	mouseRightDown  = 0x0008
	mouseRightUp    = 0x0010
	mouseMiddleDown = 0x0020
	mouseMiddleUp   = 0x0040
	mouseWheel      = 0x0800
	mouseHWheel     = 0x1000
	mouseVirtualDsk = 0x4000
	mouseAbsolute   = 0x8000

	keyExtended = 0x0001
	keyUp       = 0x0002
	keyUnicode  = 0x0004
	keyScancode = 0x0008

	smXVirtual, smYVirtual, smCXVirtual, smCYVirtual = 76, 77, 78, 79
)

type mouseInput struct {
	dx, dy    int32
	data      uint32
	flags     uint32
	time      uint32
	extraInfo uintptr
}

type keybdInput struct {
	vk, scan  uint16
	flags     uint32
	time      uint32
	extraInfo uintptr
}

// mouseEvent and keyEvent are INPUT structures: a type, then a union as large
// as its biggest member (the mouse's). The key's padding makes both the same
// size on 32 and 64 bits.
type mouseEvent struct {
	typ uint32
	mi  mouseInput
}

type keyEvent struct {
	typ uint32
	ki  keybdInput
	_   [unsafe.Sizeof(mouseInput{}) - unsafe.Sizeof(keybdInput{})]byte
}

// sendInputInjector injects with SendInput into the input desktop of the
// user's session. A program running as the user is refused on the secure
// desktop (a UAC prompt, the lock screen); the error is returned and the event
// is lost, which is the limit the technician is told about.
type sendInputInjector struct {
	mu sync.Mutex
}

func newInjector() Injector { return &sendInputInjector{} }

func metric(i uintptr) int { r, _, _ := procGetSystemMetrics.Call(i); return int(signed32(r)) }

func (s *sendInputInjector) Inject(in qadirect.Input, m qadirect.Monitor) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	switch in.Type {
	case qadirect.InputMove, qadirect.InputDown, qadirect.InputUp:
		flags := uint32(mouseMove | mouseAbsolute | mouseVirtualDsk)
		vx, vy, vw, vh := metric(smXVirtual), metric(smYVirtual), metric(smCXVirtual), metric(smCYVirtual)
		if vw < 2 || vh < 2 {
			return errors.New("no virtual screen")
		}
		// The bar the user holds the switches on cannot be clicked by the
		// technician; only the person at the computer can.
		if in.Type != qadirect.InputMove && insideProtected(clamp(in.X, 0, m.W-1)+m.X, clamp(in.Y, 0, m.H-1)+m.Y) {
			return errors.New("the user's own controls are not for the technician")
		}
		x := clamp(in.X, 0, m.W-1) + m.X - vx
		y := clamp(in.Y, 0, m.H-1) + m.Y - vy
		nx, ny := x*65535/(vw-1), y*65535/(vh-1)
		switch in.Type {
		case qadirect.InputDown:
			flags |= buttonFlag(in.Button, true)
		case qadirect.InputUp:
			flags |= buttonFlag(in.Button, false)
		}
		return sendMouse(mouseInput{dx: i32(nx), dy: i32(ny), flags: flags})
	case qadirect.InputWheel:
		var err error
		if in.DY != 0 {
			err = sendMouse(mouseInput{data: wheelData(-in.DY), flags: mouseWheel})
		}
		if in.DX != 0 && err == nil {
			err = sendMouse(mouseInput{data: wheelData(in.DX), flags: mouseHWheel})
		}
		return err
	case qadirect.InputKeyDown, qadirect.InputKeyUp:
		up := uint32(0)
		if in.Type == qadirect.InputKeyUp {
			up = keyUp
		}
		if k, ok := KeyFor(in.Code); ok {
			f := uint32(keyScancode) | up
			if k.Extended {
				f |= keyExtended
			}
			return sendKey(keybdInput{scan: k.Scan, flags: f})
		}
		if r, ok := Printable(in.Char); ok {
			if unit, fits := utf16Unit(r); fits {
				return sendKey(keybdInput{scan: unit, flags: keyUnicode | up})
			}
		}
		return errors.New("a key the engine does not know")
	}
	return errors.New("an event the engine does not know")
}

func clamp(v, lo, hi int) int { return max(lo, min(v, hi)) }

func buttonFlag(b int, down bool) uint32 {
	switch {
	case b == ButtonRight && down:
		return mouseRightDown
	case b == ButtonRight:
		return mouseRightUp
	case b == ButtonMiddle && down:
		return mouseMiddleDown
	case b == ButtonMiddle:
		return mouseMiddleUp
	case down:
		return mouseLeftDown
	}
	return mouseLeftUp
}

func sendMouse(mi mouseInput) error {
	e := mouseEvent{typ: inputMouse, mi: mi}
	return send(unsafe.Pointer(&e), unsafe.Sizeof(e))
}

func sendKey(ki keybdInput) error {
	e := keyEvent{typ: inputKeyboard, ki: ki}
	return send(unsafe.Pointer(&e), unsafe.Sizeof(e))
}

func send(p unsafe.Pointer, size uintptr) error {
	r, _, err := procSendInput.Call(1, uintptr(p), size)
	if r != 1 {
		if errors.Is(err, windows.ERROR_SUCCESS) || err == nil {
			err = errors.New("the computer did not take the event")
		}
		return err
	}
	return nil
}

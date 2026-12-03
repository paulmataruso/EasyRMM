//go:build windows

package direct

import (
	"fmt"
	"runtime"
	"sync"
	"sync/atomic"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

// The "being controlled" border and bar (ADR-0095). A red frame goes round
// every screen and a bar at the top of the main screen says who is controlling
// the computer and holds the user's switches: pause (also Ctrl+Alt+P),
// clipboard and files. The windows are always on top, take no focus, and the
// frame lets clicks through. The technician cannot reach the bar: the injector
// drops pointer events inside it (protected), so only the person at the
// computer can change a switch.

var (
	procRegisterClassExW      = user32.NewProc("RegisterClassExW")
	procCreateWindowExW       = user32.NewProc("CreateWindowExW")
	procDefWindowProcW        = user32.NewProc("DefWindowProcW")
	procGetMessageW           = user32.NewProc("GetMessageW")
	procTranslateMessage      = user32.NewProc("TranslateMessage")
	procDispatchMessageW      = user32.NewProc("DispatchMessageW")
	procPostQuitMessage       = user32.NewProc("PostQuitMessage")
	procPostMessageW          = user32.NewProc("PostMessageW")
	procDestroyWindow         = user32.NewProc("DestroyWindow")
	procShowWindow            = user32.NewProc("ShowWindow")
	procSetWindowRgn          = user32.NewProc("SetWindowRgn")
	procSetLayeredWindowAttrs = user32.NewProc("SetLayeredWindowAttributes")
	procRegisterHotKey        = user32.NewProc("RegisterHotKey")
	procUnregisterHotKey      = user32.NewProc("UnregisterHotKey")
	procBeginPaint            = user32.NewProc("BeginPaint")
	procEndPaint              = user32.NewProc("EndPaint")
	procInvalidateRect        = user32.NewProc("InvalidateRect")
	procLoadCursorW           = user32.NewProc("LoadCursorW")
	procFillRect              = user32.NewProc("FillRect")
	procDrawTextW             = user32.NewProc("DrawTextW")
	procGetModuleHandleW      = windows.NewLazySystemDLL("kernel32.dll").NewProc("GetModuleHandleW")
	procSetBkMode             = gdi32.NewProc("SetBkMode")
	procSetTextColor          = gdi32.NewProc("SetTextColor")
	procCreateSolidBrush      = gdi32.NewProc("CreateSolidBrush")
	procCreateRectRgn         = gdi32.NewProc("CreateRectRgn")
	procCombineRgn            = gdi32.NewProc("CombineRgn")
	procCreateFontW           = gdi32.NewProc("CreateFontW")
	procSetWindowPos          = user32.NewProc("SetWindowPos")
)

const (
	wsPopup        = 0x80000000
	wsExTopmost    = 0x00000008
	wsExTransp     = 0x00000020
	wsExToolWindow = 0x00000080
	wsExLayered    = 0x00080000
	wsExNoActivate = 0x08000000

	wmDestroy       = 0x0002
	wmClose         = 0x0010
	wmPaint         = 0x000F
	wmMouseActivate = 0x0021
	wmLButtonDown   = 0x0201
	wmHotKey        = 0x0312

	swShowNoActivate = 4
	hwndTopmost      = ^uintptr(0) // (HWND)-1
	swpNoMove        = 0x2
	swpNoSize        = 0x1
	swpNoActivate    = 0x10
	maNoActivate     = 3
	lwaAlpha         = 0x2
	rgnDiff          = 4
	transparentBk    = 1
	dtVCenter        = 0x4
	dtSingleLine     = 0x20
	dtCenter         = 0x1
	dtEndEllipsis    = 0x8000
	dtNoPrefix       = 0x800
	hotkeyID         = 1
	modAlt           = 0x1
	modControl       = 0x2
	modNoRepeat      = 0x4000
	idcArrow         = 32512

	frameThickness = 4 // at 100 % scaling
	hotkeyText     = "Ctrl+Alt+P"
)

type wndClassEx struct {
	size       uint32
	style      uint32
	wndProc    uintptr
	clsExtra   int32
	wndExtra   int32
	instance   uintptr
	icon       uintptr
	cursor     uintptr
	background uintptr
	menuName   *uint16
	className  *uint16
	iconSm     uintptr
}

type point struct{ x, y int32 }

type winMsg struct {
	hwnd    uintptr
	message uint32
	wparam  uintptr
	lparam  uintptr
	time    uint32
	pt      point
}

type paintStruct struct {
	hdc         uintptr
	erase       int32
	paint       rect
	restore     int32
	incUpdate   int32
	rgbReserved [32]byte
}

type winOverlay struct {
	mu    sync.Mutex
	state *overlayState
}

// NewOverlay is the border and bar of this computer.
func NewOverlay() Overlay { return &winOverlay{} }

// overlayState is one showing: its windows live on one thread, which runs the
// message loop.
type overlayState struct {
	ctl      *Controls
	who      string
	scale    int
	bar      uintptr
	frames   []uintptr
	hotkeyOK bool
	buttons  [3]rect // pause, clipboard, files, in the bar's own pixels
	ready    chan error
	done     chan struct{}
	font     uintptr
}

// current is the showing the window procedure talks to; a computer has one.
var (
	current  atomic.Pointer[overlayState]
	wndProcC = syscall.NewCallback(wndProc)
	classes  sync.Once
	classErr error
)

func (o *winOverlay) Show(who string, c *Controls) error {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.state != nil {
		return nil
	}
	s := &overlayState{ctl: c, who: who, ready: make(chan error, 1), done: make(chan struct{})}
	go s.run()
	if err := <-s.ready; err != nil {
		<-s.done
		return err
	}
	o.state = s
	return nil
}

func (o *winOverlay) Hide() {
	o.mu.Lock()
	s := o.state
	o.state = nil
	o.mu.Unlock()
	if s == nil {
		return
	}
	_, _, _ = procPostMessageW.Call(s.bar, wmClose, 0, 0)
	<-s.done
}

func utf16(s string) *uint16 { p, _ := syscall.UTF16PtrFromString(s); return p }

func registerClasses() error {
	classes.Do(func() {
		inst, _, _ := procGetModuleHandleW.Call(0)
		arrow, _, _ := procLoadCursorW.Call(0, idcArrow)
		red, _, _ := procCreateSolidBrush.Call(rgb(200, 30, 30))
		dark, _, _ := procCreateSolidBrush.Call(rgb(150, 20, 20))
		for _, c := range []struct {
			name  string
			brush uintptr
		}{{"EasyRMMQABorder", red}, {"EasyRMMQABar", dark}} {
			wc := wndClassEx{size: u32(int64(unsafe.Sizeof(wndClassEx{}))), wndProc: wndProcC, instance: inst, cursor: arrow, background: c.brush, className: utf16(c.name)}
			if r, _, err := procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc))); r == 0 {
				classErr = fmt.Errorf("registering the window class: %w", err)
				return
			}
		}
	})
	return classErr
}

func rgb(r, g, b uint32) uintptr { return uintptr(r | g<<8 | b<<16) }

// run builds the windows and runs their message loop on one OS thread.
func (s *overlayState) run() {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	defer close(s.done)
	if err := s.build(); err != nil {
		s.destroy()
		s.ready <- err
		return
	}
	current.Store(s)
	s.ready <- nil
	var m winMsg
	for {
		r, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(r) <= 0 { //nolint:gosec // GetMessage returns -1, 0 or a positive number
			break
		}
		_, _, _ = procTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
		_, _, _ = procDispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
	}
	current.Store(nil)
	protected.Store(nil)
	s.destroy()
}

func (s *overlayState) build() error {
	if err := registerClasses(); err != nil {
		return err
	}
	mons, err := monitors()
	if err != nil {
		return err
	}
	inst, _, _ := procGetModuleHandleW.Call(0)
	main := mons[0]
	s.scale = max(100, main.Scale)
	thick := max(3, frameThickness*s.scale/100)
	for _, m := range mons {
		h, _, err := procCreateWindowExW.Call(wsExTopmost|wsExToolWindow|wsExNoActivate|wsExLayered|wsExTransp,
			uintptr(unsafe.Pointer(utf16("EasyRMMQABorder"))), 0, wsPopup, uintptr(m.X), uintptr(m.Y), uintptr(m.W), uintptr(m.H), 0, 0, inst, 0)
		if h == 0 {
			return fmt.Errorf("making the border: %w", err)
		}
		s.frames = append(s.frames, h)
		outer, _, _ := procCreateRectRgn.Call(0, 0, uintptr(m.W), uintptr(m.H))
		inner, _, _ := procCreateRectRgn.Call(uintptr(thick), uintptr(thick), uintptr(max(thick+1, m.W-thick)), uintptr(max(thick+1, m.H-thick)))
		_, _, _ = procCombineRgn.Call(outer, outer, inner, rgnDiff)
		_, _, _ = procDeleteObject.Call(inner)
		_, _, _ = procSetWindowRgn.Call(h, outer, 1) // the window owns outer now
		_, _, _ = procSetLayeredWindowAttrs.Call(h, 0, 255, lwaAlpha)
	}
	bw, bh := 760*s.scale/100, 44*s.scale/100
	bx, by := main.X+(main.W-bw)/2, main.Y
	bar, _, err := procCreateWindowExW.Call(wsExTopmost|wsExToolWindow|wsExNoActivate,
		uintptr(unsafe.Pointer(utf16("EasyRMMQABar"))), 0, wsPopup, uintptr(bx), uintptr(by), uintptr(bw), uintptr(bh), 0, 0, inst, 0)
	if bar == 0 {
		return fmt.Errorf("making the bar: %w", err)
	}
	s.bar = bar
	pad := 6 * s.scale / 100
	x := 310 * s.scale / 100
	for i, w := range []int{170, 130, 110} {
		ww := w * s.scale / 100
		s.buttons[i] = rect{int32(x), int32(pad), int32(x + ww), int32(bh - pad)} //nolint:gosec // a few hundred pixels
		x += ww + pad
	}
	font, _, _ := procCreateFontW.Call(uintptr(^(16*s.scale/100)+1), 0, 0, 0, 600, 0, 0, 0, 1, 0, 0, 5, 0, uintptr(unsafe.Pointer(utf16("Segoe UI"))))
	s.font = font
	// The hotkey is the user's way to pause without the mouse.
	r, _, _ := procRegisterHotKey.Call(bar, hotkeyID, modControl|modAlt|modNoRepeat, 'P')
	s.hotkeyOK = r != 0
	protected.Store(&screenRect{bx, by, bx + bw, by + bh})
	// The borders first, then the bar above them, all on top and unfocused.
	for _, h := range s.frames {
		_, _, _ = procShowWindow.Call(h, swShowNoActivate)
		_, _, _ = procSetWindowPos.Call(h, hwndTopmost, 0, 0, 0, 0, swpNoMove|swpNoSize|swpNoActivate)
	}
	_, _, _ = procShowWindow.Call(bar, swShowNoActivate)
	_, _, _ = procSetWindowPos.Call(bar, hwndTopmost, 0, 0, 0, 0, swpNoMove|swpNoSize|swpNoActivate)
	return nil
}

func (s *overlayState) destroy() {
	if s.hotkeyOK {
		_, _, _ = procUnregisterHotKey.Call(s.bar, hotkeyID)
	}
	for _, h := range s.frames {
		_, _, _ = procDestroyWindow.Call(h)
	}
	if s.bar != 0 {
		_, _, _ = procDestroyWindow.Call(s.bar)
	}
	if s.font != 0 {
		_, _, _ = procDeleteObject.Call(s.font)
	}
}

func wndProc(hwnd, msg, wparam, lparam uintptr) uintptr {
	s := current.Load()
	switch {
	case msg == wmMouseActivate:
		return maNoActivate
	case s == nil:
	case msg == wmClose && hwnd == s.bar:
		_, _, _ = procPostQuitMessage.Call(0)
		return 0
	case msg == wmPaint && hwnd == s.bar:
		s.paint()
		return 0
	case msg == wmLButtonDown && hwnd == s.bar:
		s.click(int32(int16(lparam&0xffff)), int32(int16((lparam>>16)&0xffff))) //nolint:gosec // client coordinates, two signed 16-bit halves
		return 0
	case msg == wmHotKey && hwnd == s.bar:
		s.ctl.SetPaused(!s.ctl.Paused())
		_, _, _ = procInvalidateRect.Call(s.bar, 0, 1)
		return 0
	}
	r, _, _ := procDefWindowProcW.Call(hwnd, msg, wparam, lparam)
	return r
}

func (s *overlayState) click(x, y int32) {
	for i, b := range s.buttons {
		if x < b.left || x >= b.right || y < b.top || y >= b.bottom {
			continue
		}
		switch i {
		case 0:
			s.ctl.SetPaused(!s.ctl.Paused())
		case 1:
			s.ctl.SetClipboard(!s.ctl.ClipboardOn())
		case 2:
			s.ctl.SetFiles(!s.ctl.FilesOn())
		}
		_, _, _ = procInvalidateRect.Call(s.bar, 0, 1)
		return
	}
}

func (s *overlayState) paint() {
	var ps paintStruct
	hdc, _, _ := procBeginPaint.Call(s.bar, uintptr(unsafe.Pointer(&ps)))
	if hdc == 0 {
		return
	}
	defer func() { _, _, _ = procEndPaint.Call(s.bar, uintptr(unsafe.Pointer(&ps))) }()
	paused := s.ctl.Paused()
	bg := rgb(150, 20, 20)
	if paused {
		bg = rgb(150, 100, 0)
	}
	brush, _, _ := procCreateSolidBrush.Call(bg)
	btn, _, _ := procCreateSolidBrush.Call(rgb(245, 245, 245))
	defer func() { _, _, _ = procDeleteObject.Call(brush); _, _, _ = procDeleteObject.Call(btn) }()
	full := rect{0, 0, int32(760 * s.scale / 100), int32(44 * s.scale / 100)} //nolint:gosec // a few hundred pixels
	_, _, _ = procFillRect.Call(hdc, uintptr(unsafe.Pointer(&full)), brush)
	_, _, _ = procSelectObject.Call(hdc, s.font)
	_, _, _ = procSetBkMode.Call(hdc, transparentBk)
	_, _, _ = procSetTextColor.Call(hdc, rgb(255, 255, 255))
	msg := s.who + " is controlling this computer"
	if paused {
		msg = "Paused. Nothing is shared."
	}
	text := rect{int32(10 * s.scale / 100), 0, s.buttons[0].left - int32(6*s.scale/100), full.bottom} //nolint:gosec // a few hundred pixels
	draw := func(t string, r *rect, flags uintptr) {
		p, _ := syscall.UTF16FromString(t)
		_, _, _ = procDrawTextW.Call(hdc, uintptr(unsafe.Pointer(&p[0])), ^uintptr(0), uintptr(unsafe.Pointer(r)), flags)
	}
	draw(msg, &text, dtVCenter|dtSingleLine|dtEndEllipsis|dtNoPrefix)
	labels := [3]string{"Pause (" + hotkeyText + ")", "Clipboard: " + onOff(s.ctl.ClipboardOn()), "Files: " + onOff(s.ctl.FilesOn())}
	if !s.hotkeyOK {
		labels[0] = "Pause"
	}
	if paused {
		labels[0] = "Resume"
		if s.hotkeyOK {
			labels[0] = "Resume (" + hotkeyText + ")"
		}
	}
	_, _, _ = procSetTextColor.Call(hdc, rgb(30, 30, 30))
	for i, b := range s.buttons {
		br := b
		_, _, _ = procFillRect.Call(hdc, uintptr(unsafe.Pointer(&br)), btn)
		draw(labels[i], &br, dtVCenter|dtSingleLine|dtCenter|dtEndEllipsis|dtNoPrefix)
	}
}

func onOff(v bool) string {
	if v {
		return "on"
	}
	return "off"
}

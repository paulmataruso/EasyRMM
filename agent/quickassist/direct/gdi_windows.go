//go:build windows

package direct

import (
	"errors"
	"fmt"
	"sync"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

var (
	user32 = windows.NewLazySystemDLL("user32.dll")
	gdi32  = windows.NewLazySystemDLL("gdi32.dll")

	procEnumDisplayMonitors   = user32.NewProc("EnumDisplayMonitors")
	procGetMonitorInfoW       = user32.NewProc("GetMonitorInfoW")
	procGetDC                 = user32.NewProc("GetDC")
	procReleaseDC             = user32.NewProc("ReleaseDC")
	procOpenInputDesktop      = user32.NewProc("OpenInputDesktop")
	procCloseDesktop          = user32.NewProc("CloseDesktop")
	procGetUserObjectInfo     = user32.NewProc("GetUserObjectInformationW")
	procSetProcessDPIAwareCtx = user32.NewProc("SetProcessDpiAwarenessContext")
	procSetProcessDPIAware    = user32.NewProc("SetProcessDPIAware")
	procGetDpiForMonitor      = windows.NewLazySystemDLL("shcore.dll").NewProc("GetDpiForMonitor")

	procCreateCompatibleDC = gdi32.NewProc("CreateCompatibleDC")
	procCreateDIBSection   = gdi32.NewProc("CreateDIBSection")
	procSelectObject       = gdi32.NewProc("SelectObject")
	procBitBlt             = gdi32.NewProc("BitBlt")
	procDeleteObject       = gdi32.NewProc("DeleteObject")
	procDeleteDC           = gdi32.NewProc("DeleteDC")
)

type rect struct{ left, top, right, bottom int32 }

type monitorInfo struct {
	size    uint32
	monitor rect
	work    rect
	flags   uint32
}

type bitmapInfoHeader struct {
	size          uint32
	width, height int32
	planes, bits  uint16
	compression   uint32
	sizeImage     uint32
	xPPM, yPPM    int32
	used, imp     uint32
}

const (
	srccopy    = 0x00CC0020
	captureblt = 0x40000000
	uoiName    = 2
	// The desktop a user works on is called "Default"; a UAC prompt, the lock
	// screen and the sign-in screen are on others.
	userDesktop = "Default"
)

var dpiOnce sync.Once

// makeDPIAware makes the process work in physical pixels, so the pictures and
// the pointer coordinates agree on every screen scaling. A process that was
// made aware before keeps its mode.
func makeDPIAware() {
	dpiOnce.Do(func() {
		const perMonitorV2 = ^uintptr(3) // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 is (HANDLE)-4
		if r, _, _ := procSetProcessDPIAwareCtx.Call(perMonitorV2); r == 0 {
			_, _, _ = procSetProcessDPIAware.Call()
		}
	})
}

// monitors lists the screens in the pixels of the virtual desktop.
func monitors() ([]qadirect.Monitor, error) {
	makeDPIAware()
	var out []qadirect.Monitor
	cb := syscall.NewCallback(func(h, _, _, _ uintptr) uintptr {
		mi := monitorInfo{size: u32(int64(unsafe.Sizeof(monitorInfo{})))}
		if r, _, _ := procGetMonitorInfoW.Call(h, uintptr(unsafe.Pointer(&mi))); r != 0 {
			out = append(out, qadirect.Monitor{X: int(mi.monitor.left), Y: int(mi.monitor.top),
				W: int(mi.monitor.right - mi.monitor.left), H: int(mi.monitor.bottom - mi.monitor.top), Primary: mi.flags&1 != 0, Scale: displayScale(h)})
		}
		return 1
	})
	if r, _, err := procEnumDisplayMonitors.Call(0, 0, cb, 0); r == 0 {
		return nil, fmt.Errorf("listing the screens: %w", err)
	}
	if len(out) == 0 {
		return nil, errors.New("the computer has no screen to share")
	}
	// The primary screen is first, then by position.
	for i := range out {
		if out[i].Primary {
			out[0], out[i] = out[i], out[0]
			break
		}
	}
	for i := range out {
		out[i].ID = i
	}
	return out, nil
}

// displayScale is the screen's scaling in percent (100, 125, 150 ...), from
// its effective DPI.
func displayScale(h uintptr) int {
	if procGetDpiForMonitor.Find() != nil {
		return 100
	}
	var dx, dy uint32
	const effectiveDPI = 0
	if r, _, _ := procGetDpiForMonitor.Call(h, effectiveDPI, uintptr(unsafe.Pointer(&dx)), uintptr(unsafe.Pointer(&dy))); r != 0 || dx == 0 {
		return 100
	}
	return int(dx) * 100 / 96
}

// secureDesktop says the input desktop is not the user's: the computer shows a
// UAC prompt or the lock screen, which a program running as the user cannot
// open (OpenInputDesktop is refused) or can only see as "Winlogon".
func secureDesktop() bool {
	h, _, _ := procOpenInputDesktop.Call(0, 0, 0x0001) // DESKTOP_READOBJECTS
	if h == 0 {
		return true
	}
	defer func() { _, _, _ = procCloseDesktop.Call(h) }()
	var name [64]uint16
	var need uint32
	if r, _, _ := procGetUserObjectInfo.Call(h, uoiName, uintptr(unsafe.Pointer(&name[0])), uintptr(len(name)*2), uintptr(unsafe.Pointer(&need))); r == 0 {
		return true
	}
	return windows.UTF16ToString(name[:]) != userDesktop
}

// gdiCapturer takes pictures with BitBlt: slow on a busy screen but it works on
// every Windows, in a session without a GPU, and in a virtual machine.
type gdiCapturer struct {
	mons []qadirect.Monitor
	mu   sync.Mutex
	dc   uintptr // a memory device context
	bmp  uintptr
	bits unsafe.Pointer
	w, h int
}

func newGDI() (*gdiCapturer, error) {
	mons, err := monitors()
	if err != nil {
		return nil, err
	}
	return &gdiCapturer{mons: mons}, nil
}

func (g *gdiCapturer) Monitors() ([]qadirect.Monitor, error) { return g.mons, nil }

func (g *gdiCapturer) Secure() bool { return secureDesktop() }

func (g *gdiCapturer) Grab(i int, img *Image) (bool, error) {
	if i < 0 || i >= len(g.mons) {
		return false, errors.New("no such screen")
	}
	m := g.mons[i]
	g.mu.Lock()
	defer g.mu.Unlock()
	if g.dc == 0 || g.w != m.W || g.h != m.H {
		if err := g.makeSurface(m.W, m.H); err != nil {
			return false, err
		}
	}
	screen, _, _ := procGetDC.Call(0)
	if screen == 0 {
		return false, errors.New("the screen is not available")
	}
	defer func() { _, _, _ = procReleaseDC.Call(0, screen) }()
	if r, _, err := procBitBlt.Call(g.dc, 0, 0, uintptr(m.W), uintptr(m.H), screen, uintptr(m.X), uintptr(m.Y), srccopy|captureblt); r == 0 {
		return false, fmt.Errorf("copying the screen: %w", err)
	}
	src := unsafe.Slice((*byte)(g.bits), m.W*m.H*4)
	for y := range m.H {
		copy(img.Pix[y*img.Stride:y*img.Stride+m.W*4], src[y*m.W*4:(y+1)*m.W*4])
	}
	return true, nil
}

func (g *gdiCapturer) makeSurface(w, h int) error {
	g.release()
	screen, _, _ := procGetDC.Call(0)
	if screen == 0 {
		return errors.New("the screen is not available")
	}
	defer func() { _, _, _ = procReleaseDC.Call(0, screen) }()
	dc, _, _ := procCreateCompatibleDC.Call(screen)
	if dc == 0 {
		return errors.New("making a drawing surface failed")
	}
	hdr := bitmapInfoHeader{size: u32(int64(unsafe.Sizeof(bitmapInfoHeader{}))), width: i32(w), height: -i32(h), planes: 1, bits: 32}
	var bits unsafe.Pointer
	bmp, _, _ := procCreateDIBSection.Call(dc, uintptr(unsafe.Pointer(&hdr)), 0, uintptr(unsafe.Pointer(&bits)), 0, 0)
	if bmp == 0 || bits == nil {
		_, _, _ = procDeleteDC.Call(dc)
		return errors.New("making a picture buffer failed")
	}
	_, _, _ = procSelectObject.Call(dc, bmp)
	g.dc, g.bmp, g.bits, g.w, g.h = dc, bmp, bits, w, h
	return nil
}

func (g *gdiCapturer) release() {
	if g.bmp != 0 {
		_, _, _ = procDeleteObject.Call(g.bmp)
	}
	if g.dc != 0 {
		_, _, _ = procDeleteDC.Call(g.dc)
	}
	g.dc, g.bmp, g.bits = 0, 0, nil
}

func (g *gdiCapturer) Close() error {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.release()
	return nil
}

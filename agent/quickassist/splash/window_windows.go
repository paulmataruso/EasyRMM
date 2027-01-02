package splash

import (
	"errors"
	"image"
	"image/color"
	"image/draw"
	"math"
	"runtime"
	"syscall"
	"unsafe"

	xdraw "golang.org/x/image/draw"
	"golang.org/x/sys/windows"
)

// The window is plain Win32 through golang.org/x/sys/windows: one window
// class, static drawing in WM_PAINT, and BUTTON and EDIT child controls. It
// runs on its own locked thread, since a window belongs to the thread that
// made it, and the runner talks to it only through the Machine.

var (
	user32   = windows.NewLazySystemDLL("user32.dll")
	gdi32    = windows.NewLazySystemDLL("gdi32.dll")
	kernel32 = windows.NewLazySystemDLL("kernel32.dll")

	pRegisterClassEx    = user32.NewProc("RegisterClassExW")
	pCreateWindowEx     = user32.NewProc("CreateWindowExW")
	pDefWindowProc      = user32.NewProc("DefWindowProcW")
	pGetMessage         = user32.NewProc("GetMessageW")
	pTranslateMessage   = user32.NewProc("TranslateMessage")
	pDispatchMessage    = user32.NewProc("DispatchMessageW")
	pIsDialogMessage    = user32.NewProc("IsDialogMessageW")
	pPostMessage        = user32.NewProc("PostMessageW")
	pPostQuitMessage    = user32.NewProc("PostQuitMessage")
	pDestroyWindow      = user32.NewProc("DestroyWindow")
	pShowWindow         = user32.NewProc("ShowWindow")
	pSetWindowText      = user32.NewProc("SetWindowTextW")
	pGetWindowText      = user32.NewProc("GetWindowTextW")
	pGetWindowTextLen   = user32.NewProc("GetWindowTextLengthW")
	pInvalidateRect     = user32.NewProc("InvalidateRect")
	pBeginPaint         = user32.NewProc("BeginPaint")
	pEndPaint           = user32.NewProc("EndPaint")
	pFillRect           = user32.NewProc("FillRect")
	pDrawText           = user32.NewProc("DrawTextW")
	pLoadCursor         = user32.NewProc("LoadCursorW")
	pSetWindowPos       = user32.NewProc("SetWindowPos")
	pGetSystemMetrics   = user32.NewProc("GetSystemMetrics")
	pAdjustWindowRect   = user32.NewProc("AdjustWindowRectEx")
	pSendMessage        = user32.NewProc("SendMessageW")
	pSetFocus           = user32.NewProc("SetFocus")
	pSetForeground      = user32.NewProc("SetForegroundWindow")
	pSetProcessDPIAware = user32.NewProc("SetProcessDPIAware")
	pGetDC              = user32.NewProc("GetDC")
	pReleaseDC          = user32.NewProc("ReleaseDC")

	pCreateFont      = gdi32.NewProc("CreateFontW")
	pSelectObject    = gdi32.NewProc("SelectObject")
	pDeleteObject    = gdi32.NewProc("DeleteObject")
	pSetBkMode       = gdi32.NewProc("SetBkMode")
	pSetTextColor    = gdi32.NewProc("SetTextColor")
	pCreateSolidBr   = gdi32.NewProc("CreateSolidBrush")
	pStretchDIBits   = gdi32.NewProc("StretchDIBits")
	pGetDeviceCaps   = gdi32.NewProc("GetDeviceCaps")
	pGetModuleHandle = kernel32.NewProc("GetModuleHandleW")
)

const (
	wmDestroy    = 0x0002
	wmClose      = 0x0010
	wmPaint      = 0x000F
	wmEraseBkgnd = 0x0014
	wmCommand    = 0x0111
	wmSetFont    = 0x0030
	wmApp        = 0x8000
	wmUpdate     = wmApp + 1
	wmFinish     = wmApp + 2

	wsOverlapped  = 0x00000000
	wsCaption     = 0x00C00000
	wsSysMenu     = 0x00080000
	wsMinimizeBox = 0x00020000
	wsChild       = 0x40000000
	wsVisible     = 0x10000000
	wsTabStop     = 0x00010000
	wsBorder      = 0x00800000
	bsPushButton  = 0x0
	bsDefPush     = 0x1
	esAutoHScroll = 0x80

	swHide = 0
	swShow = 5

	swpNoSize     = 0x1
	swpNoMove     = 0x2
	swpNoZOrder   = 0x4
	swpShowWindow = 0x40

	dtWordBreak   = 0x10
	dtCalcRect    = 0x400
	dtNoPrefix    = 0x800
	dtLeft        = 0x0
	dtCenter      = 0x1
	dtEditControl = 0x2000

	transparent = 1
	idcArrow    = 32512
	logPixelsX  = 88
	smCxScreen  = 0
	smCyScreen  = 1

	idBtn1 = 1001
	idBtn2 = 1002
	idEdit = 1003

	colorWindow = 5
)

var hwndTopMost = ^uintptr(0)   // HWND_TOPMOST (-1)
var hwndNoTopMost = ^uintptr(1) // HWND_NOTOPMOST (-2)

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

type msg struct {
	hwnd    uintptr
	message uint32
	wParam  uintptr
	lParam  uintptr
	time    uint32
	pt      point
	private uint32
}

type rect struct{ left, top, right, bottom int32 }

type paintStruct struct {
	hdc      uintptr
	erase    int32
	paint    rect
	restore  int32
	incUpd   int32
	reserved [32]byte
}

type bitmapInfoHeader struct {
	size          uint32
	width, height int32
	planes, bits  uint16
	compression   uint32
	sizeImage     uint32
	xppm, yppm    int32
	used, imp     uint32
}

// ErrNoWindow is returned when the window cannot be made (no desktop).
var ErrNoWindow = errors.New("the splash window could not be opened")

// Start opens the window on a thread of its own and returns once it is
// showing. The machine's changes are drawn from then on; the window closes
// when the machine is closed.
func Start(m *Machine) error {
	ready := make(chan error, 1)
	go func() {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()
		w := &window{m: m}
		if err := w.create(); err != nil {
			ready <- err
			return
		}
		ready <- nil
		w.loop()
	}()
	return <-ready
}

// Layout in device-independent pixels; scaled by the screen's DPI.
const (
	clientW  = 560
	clientH  = 430
	margin   = 24
	logoBox  = 96
	buttonW  = 132
	buttonH  = 34
	headingY = 148
	dividerY = 136
)

type window struct {
	m       *Machine
	hwnd    uintptr
	scale   float64
	fonts   map[string]uintptr
	btn     [2]uintptr
	edit    uintptr
	view    View
	logo    []byte // BGRA, logoPx square
	logoPx  int
	logoOf  image.Image
	logoBg  color.NRGBA // the color the logo was composited over
	buttons [2]string   // ids of the buttons shown
	lay     Layout      // where the blocks go for the view shown
}

var theWindow *window // the one window; the callback finds it here

func (w *window) px(v int) int32 { return int32(float64(v)*w.scale + 0.5) }

func (w *window) create() error {
	theWindow = w
	_, _, _ = pSetProcessDPIAware.Call()
	dc, _, _ := pGetDC.Call(0)
	dpi, _, _ := pGetDeviceCaps.Call(dc, logPixelsX)
	_, _, _ = pReleaseDC.Call(0, dc)
	w.scale = float64(dpi) / 96
	if w.scale < 1 {
		w.scale = 1
	}
	inst, _, _ := pGetModuleHandle.Call(0)
	cursor, _, _ := pLoadCursor.Call(0, idcArrow)
	class, _ := windows.UTF16PtrFromString("EasyRMMQuickAssistSplash")
	wc := wndClassEx{size: uint32(unsafe.Sizeof(wndClassEx{})), wndProc: syscall.NewCallback(wndProc), instance: inst, cursor: cursor, background: colorWindow + 1, className: class}
	if a, _, _ := pRegisterClassEx.Call(uintptr(unsafe.Pointer(&wc))); a == 0 {
		return ErrNoWindow
	}
	style := uintptr(wsOverlapped | wsCaption | wsSysMenu | wsMinimizeBox)
	w.lay = ComputeLayout(View{}, 0, 0)
	r := rect{0, 0, w.px(clientW), w.px(w.lay.ClientH)}
	_, _, _ = pAdjustWindowRect.Call(uintptr(unsafe.Pointer(&r)), style, 0, 0)
	sw, _, _ := pGetSystemMetrics.Call(smCxScreen)
	sh, _, _ := pGetSystemMetrics.Call(smCyScreen)
	ww, wh := int(r.right-r.left), int(r.bottom-r.top)
	title, _ := windows.UTF16PtrFromString(DefaultTitle)
	h, _, _ := pCreateWindowEx.Call(0, uintptr(unsafe.Pointer(class)), uintptr(unsafe.Pointer(title)), style,
		uintptr((int(sw)-ww)/2), uintptr((int(sh)-wh)/2), uintptr(ww), uintptr(wh), 0, 0, inst, 0)
	if h == 0 {
		return ErrNoWindow
	}
	w.hwnd = h
	w.fonts = map[string]uintptr{
		"title":   w.font(20, 600),
		"heading": w.font(14, 600),
		"body":    w.font(10, 400),
		"small":   w.font(9, 400),
		"code":    w.font(28, 700),
	}
	btn, _ := windows.UTF16PtrFromString("BUTTON")
	edit, _ := windows.UTF16PtrFromString("EDIT")
	empty, _ := windows.UTF16PtrFromString("")
	for i := range w.btn {
		w.btn[i], _, _ = pCreateWindowEx.Call(0, uintptr(unsafe.Pointer(btn)), uintptr(unsafe.Pointer(empty)), wsChild|wsTabStop|bsPushButton,
			0, 0, 0, 0, h, uintptr(idBtn1+i), inst, 0)
		_, _, _ = pSendMessage.Call(w.btn[i], wmSetFont, w.fonts["body"], 1)
	}
	w.edit, _, _ = pCreateWindowEx.Call(0, uintptr(unsafe.Pointer(edit)), uintptr(unsafe.Pointer(empty)), wsChild|wsTabStop|wsBorder|esAutoHScroll,
		0, 0, 0, 0, h, idEdit, inst, 0) //nolint:gosec // a pixel size or a Win32 handle, both small
	_, _, _ = pSendMessage.Call(w.edit, wmSetFont, w.fonts["body"], 1)
	w.m.OnChange(func() { _, _, _ = pPostMessage.Call(h, wmUpdate, 0, 0) })
	go func() {
		<-w.m.Closed()
		_, _, _ = pPostMessage.Call(h, wmFinish, 0, 0)
	}()
	w.apply()
	_, _, _ = pShowWindow.Call(h, swShow)
	_, _, _ = pSetForeground.Call(h)
	return nil
}

func (w *window) font(pt, weight int) uintptr {
	face, _ := windows.UTF16PtrFromString("Segoe UI")
	height := -int32(float64(pt) * 96 / 72 * w.scale)
	f, _, _ := pCreateFont.Call(uintptr(height), 0, 0, 0, uintptr(weight), 0, 0, 0, 1, 0, 0, 5 /* CLEARTYPE */, 0, uintptr(unsafe.Pointer(face))) //nolint:gosec // a pixel size or a Win32 handle, both small
	return f
}

func (w *window) loop() {
	var mm msg
	for {
		r, _, _ := pGetMessage.Call(uintptr(unsafe.Pointer(&mm)), 0, 0, 0)
		if int32(r) <= 0 { //nolint:gosec // a pixel size or a Win32 handle, both small
			return
		}
		if d, _, _ := pIsDialogMessage.Call(w.hwnd, uintptr(unsafe.Pointer(&mm))); d != 0 {
			continue
		}
		_, _, _ = pTranslateMessage.Call(uintptr(unsafe.Pointer(&mm)))
		_, _, _ = pDispatchMessage.Call(uintptr(unsafe.Pointer(&mm)))
	}
}

func wndProc(hwnd, message, wParam, lParam uintptr) uintptr {
	w := theWindow
	if w == nil || w.hwnd == 0 {
		r, _, _ := pDefWindowProc.Call(hwnd, message, wParam, lParam)
		return r
	}
	switch message {
	case wmEraseBkgnd:
		return 1
	case wmPaint:
		w.paint()
		return 0
	case wmUpdate:
		w.apply()
		return 0
	case wmCommand:
		if id := int(wParam & 0xffff); (id == idBtn1 || id == idBtn2) && (wParam>>16) == 0 {
			text := ""
			if n, _, _ := pGetWindowTextLen.Call(w.edit); n > 0 {
				buf := make([]uint16, n+1)
				_, _, _ = pGetWindowText.Call(w.edit, uintptr(unsafe.Pointer(&buf[0])), n+1)
				text = windows.UTF16ToString(buf)
			}
			if bid := w.buttons[id-idBtn1]; bid != "" {
				w.m.Click(bid, text)
			}
		}
		return 0
	case wmClose:
		w.m.CloseRequested()
		return 0
	case wmFinish:
		_, _, _ = pDestroyWindow.Call(hwnd)
		return 0
	case wmDestroy:
		_, _, _ = pPostQuitMessage.Call(0)
		return 0
	}
	r, _, _ := pDefWindowProc.Call(hwnd, message, wParam, lParam)
	return r
}

// apply moves the controls to the machine's view and redraws.
func (w *window) apply() {
	v := w.m.View()
	w.view = v
	title, _ := windows.UTF16PtrFromString(v.Title)
	_, _, _ = pSetWindowText.Call(w.hwnd, uintptr(unsafe.Pointer(title)))
	pal := PaletteFor(v.Theme, v.Accent)
	if v.Logo != w.logoOf || pal.Surface != w.logoBg {
		w.prepareLogo(v.Logo, pal.Surface)
	}
	w.relayout()
	// Buttons are right-aligned, the primary one last.
	n := len(v.Buttons)
	for i := range w.btn {
		w.buttons[i] = ""
		_, _, _ = pShowWindow.Call(w.btn[i], swHide)
	}
	for i, b := range v.Buttons {
		if i >= len(w.btn) {
			break
		}
		// Primary is the rightmost: order them so.
		slot := i
		if n == 2 && b.Primary {
			slot = 1
		} else if n == 2 {
			slot = 0
		}
		x := clientW - margin - buttonW*(n-slot) - 10*(n-slot-1)
		h := w.btn[slot]
		w.buttons[slot] = b.ID
		label, _ := windows.UTF16PtrFromString(b.Label)
		_, _, _ = pSetWindowText.Call(h, uintptr(unsafe.Pointer(label)))
		_, _, _ = pSetWindowPos.Call(h, 0, uintptr(w.px(x)), uintptr(w.px(w.lay.ButtonY)), uintptr(w.px(buttonW)), uintptr(w.px(buttonH)), swpShowWindow) //nolint:gosec // a pixel size or a Win32 handle, both small
		style := uintptr(bsPushButton)
		if b.Primary {
			style = bsDefPush
		}
		_, _, _ = pSendMessage.Call(h, 0x00F4 /* BM_SETSTYLE */, style, 1)
	}
	if v.Input != "" {
		_, _, _ = pSetWindowPos.Call(w.edit, 0, uintptr(w.px(margin)), uintptr(w.px(w.lay.InputY)), uintptr(w.px(clientW-2*margin)), uintptr(w.px(layoutInputH)), swpShowWindow) //nolint:gosec // a pixel size or a Win32 handle, both small
		_, _, _ = pSetFocus.Call(w.edit)
	} else {
		_, _, _ = pShowWindow.Call(w.edit, swHide)
		w.setEditText("")
	}
	after := hwndNoTopMost
	if v.TopMost {
		after = hwndTopMost
	}
	_, _, _ = pSetWindowPos.Call(w.hwnd, after, 0, 0, 0, 0, swpNoMove|swpNoSize)
	_, _, _ = pInvalidateRect.Call(w.hwnd, 0, 0)
}

func (w *window) setEditText(s string) {
	t, _ := windows.UTF16PtrFromString(s)
	_, _, _ = pSetWindowText.Call(w.edit, uintptr(unsafe.Pointer(t)))
}

// prepareLogo scales the logo to the box (keeping its proportions) and lays
// it over white as a bottom-up-free BGRA bitmap, ready for StretchDIBits.
func (w *window) prepareLogo(img image.Image, bg color.NRGBA) {
	w.logoOf = img
	w.logoBg = bg
	if img == nil {
		w.logo = nil
		return
	}
	px := int(w.px(logoBox))
	b := img.Bounds()
	sw, sh := b.Dx(), b.Dy()
	if sw == 0 || sh == 0 {
		w.logo = nil
		return
	}
	dw, dh := px, px
	if sw >= sh {
		dh = max(1, px*sh/sw)
	} else {
		dw = max(1, px*sw/sh)
	}
	scaled := image.NewNRGBA(image.Rect(0, 0, dw, dh))
	xdraw.CatmullRom.Scale(scaled, scaled.Bounds(), img, b, xdraw.Over, nil)
	canvas := image.NewRGBA(image.Rect(0, 0, px, px))
	draw.Draw(canvas, canvas.Bounds(), image.NewUniform(color.White), image.Point{}, draw.Src)
	off := image.Pt((px-dw)/2, (px-dh)/2)
	draw.Draw(canvas, scaled.Bounds().Add(off), scaled, image.Point{}, draw.Over)
	bgra := make([]byte, len(canvas.Pix))
	for i := 0; i+3 < len(canvas.Pix); i += 4 {
		bgra[i], bgra[i+1], bgra[i+2], bgra[i+3] = canvas.Pix[i+2], canvas.Pix[i+1], canvas.Pix[i], 255
	}
	w.logo, w.logoPx = bgra, px
}

func rgb(r, g, b byte) uintptr { return uintptr(r) | uintptr(g)<<8 | uintptr(b)<<16 }

func nrgb(c color.NRGBA) uintptr { return rgb(c.R, c.G, c.B) }

func (w *window) paint() {
	var ps paintStruct
	hdc, _, _ := pBeginPaint.Call(w.hwnd, uintptr(unsafe.Pointer(&ps)))
	defer func() { _, _, _ = pEndPaint.Call(w.hwnd, uintptr(unsafe.Pointer(&ps))) }()
	v := w.view
	pal := PaletteFor(v.Theme, v.Accent)
	bg, _, _ := pCreateSolidBr.Call(nrgb(pal.Bg))
	defer func() { _, _, _ = pDeleteObject.Call(bg) }()
	all := rect{0, 0, w.px(clientW), w.px(w.lay.ClientH)}
	_, _, _ = pFillRect.Call(hdc, uintptr(unsafe.Pointer(&all)), bg)
	_, _, _ = pSetBkMode.Call(hdc, transparent)
	if w.logo != nil {
		bi := bitmapInfoHeader{size: uint32(unsafe.Sizeof(bitmapInfoHeader{})), width: int32(w.logoPx), height: -int32(w.logoPx), planes: 1, bits: 32} //nolint:gosec // a pixel size or a Win32 handle, both small
		_, _, _ = pStretchDIBits.Call(hdc, uintptr(w.px(margin)), uintptr(w.px(margin)), uintptr(w.logoPx), uintptr(w.logoPx),                         //nolint:gosec // a pixel size
			0, 0, uintptr(w.logoPx), uintptr(w.logoPx), uintptr(unsafe.Pointer(&w.logo[0])), uintptr(unsafe.Pointer(&bi)), 0, 0x00CC0020 /* SRCCOPY */)
	}
	textX := margin + logoBox + 16
	w.text(hdc, "title", v.Title, textX, margin, clientW-textX-margin, 36, nrgb(pal.Text), dtNoPrefix)
	w.text(hdc, "body", v.Message, textX, margin+40, clientW-textX-margin, 56, nrgb(pal.Subtext), dtWordBreak|dtNoPrefix)
	line := rect{w.px(margin), w.px(dividerY), w.px(clientW - margin), w.px(dividerY + 1)}
	div, _, _ := pCreateSolidBr.Call(nrgb(pal.Divider))
	_, _, _ = pFillRect.Call(hdc, uintptr(unsafe.Pointer(&line)), div)
	_, _, _ = pDeleteObject.Call(div)
	w.text(hdc, "heading", v.Heading, margin, headingY, clientW-2*margin, 28, nrgb(pal.Text), dtNoPrefix)
	l := w.lay
	w.text(hdc, "body", v.Detail, margin, l.DetailY, clientW-2*margin, l.DetailH, nrgb(pal.Subtext), dtWordBreak|dtNoPrefix)
	if v.Input != "" {
		w.text(hdc, "small", v.Input, margin, l.LabelY, clientW-2*margin, layoutLabelH, nrgb(pal.Subtext), dtNoPrefix)
	}
	if v.Code != "" && v.Input == "" {
		w.text(hdc, "small", "Your session code", margin, l.LabelY, clientW-2*margin, layoutLabelH, nrgb(pal.Subtext), dtNoPrefix)
		w.text(hdc, "code", v.Code, margin, l.CodeY, clientW-2*margin, layoutCodeH, nrgb(pal.Accent), dtNoPrefix)
	}
	if v.Notice != "" {
		w.text(hdc, "small", v.Notice, margin, l.NoticeY, clientW-2*margin, l.NoticeH, nrgb(pal.Notice), dtWordBreak|dtNoPrefix)
	}
}

// measure is the height, in device-independent pixels, that s needs in the
// font and the width (device-independent) it is drawn in, as the screen's
// font metrics give it at the current DPI.
func (w *window) measure(font, s string, wd int) int {
	if s == "" {
		return 0
	}
	p, err := windows.UTF16FromString(s)
	if err != nil {
		return 0
	}
	dc, _, _ := pGetDC.Call(0)
	defer func() { _, _, _ = pReleaseDC.Call(0, dc) }()
	old, _, _ := pSelectObject.Call(dc, w.fonts[font])
	defer func() { _, _, _ = pSelectObject.Call(dc, old) }()
	r := rect{0, 0, w.px(wd), 0}
	_, _, _ = pDrawText.Call(dc, uintptr(unsafe.Pointer(&p[0])), uintptr(len(p)-1), uintptr(unsafe.Pointer(&r)), dtCalcRect|dtWordBreak|dtNoPrefix|dtLeft)
	return int(math.Ceil(float64(r.bottom-r.top)/w.scale)) + 2
}

// relayout measures the wrapping text of the view shown, places the blocks
// under it, and sizes the window's client area to hold them.
func (w *window) relayout() {
	v := w.view
	old := w.lay.ClientH
	w.lay = ComputeLayout(v, w.measure("body", v.Detail, clientW-2*margin), w.measure("small", v.Notice, clientW-2*margin))
	if w.lay.ClientH == old {
		return
	}
	style := uintptr(wsOverlapped | wsCaption | wsSysMenu | wsMinimizeBox)
	r := rect{0, 0, w.px(clientW), w.px(w.lay.ClientH)}
	_, _, _ = pAdjustWindowRect.Call(uintptr(unsafe.Pointer(&r)), style, 0, 0)
	_, _, _ = pSetWindowPos.Call(w.hwnd, 0, 0, 0, uintptr(r.right-r.left), uintptr(r.bottom-r.top), swpNoMove|swpNoZOrder)
}

func (w *window) text(hdc uintptr, font, s string, x, y, wd, ht int, col uintptr, flags uintptr) {
	if s == "" {
		return
	}
	old, _, _ := pSelectObject.Call(hdc, w.fonts[font])
	_, _, _ = pSetTextColor.Call(hdc, col)
	p, err := windows.UTF16FromString(s)
	if err != nil {
		return
	}
	r := rect{w.px(x), w.px(y), w.px(x + wd), w.px(y + ht)}
	_, _, _ = pDrawText.Call(hdc, uintptr(unsafe.Pointer(&p[0])), uintptr(len(p)-1), uintptr(unsafe.Pointer(&r)), flags|dtLeft)
	_, _, _ = pSelectObject.Call(hdc, old)
}

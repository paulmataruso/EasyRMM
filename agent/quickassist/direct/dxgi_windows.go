//go:build windows

package direct

import (
	"errors"
	"fmt"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

// DXGI desktop duplication through the COM interfaces' method tables, with no
// cgo and no library: the changed frames come from the graphics driver, which
// is much cheaper than copying the whole screen with GDI. It is not available
// on every computer (a virtual machine without a GPU, a remote session), and
// then the caller uses GDI.

var (
	d3d11              = windows.NewLazySystemDLL("d3d11.dll")
	procD3D11CreateDev = d3d11.NewProc("D3D11CreateDevice")
)

const (
	d3dDriverHardware = 1
	d3dDriverWarp     = 5
	d3d11SDKVersion   = 7
	d3d11BGRASupport  = 0x20
	d3d11UsageStaging = 3
	d3d11CPURead      = 0x20000
	d3d11MapRead      = 1
	dxgiFormatBGRA    = 87

	hrWaitTimeout = 0x887A0027
	hrAccessLost  = 0x887A0026
)

var (
	iidDXGIDevice    = windows.GUID{Data1: 0x54ec77fa, Data2: 0x1377, Data3: 0x44e6, Data4: [8]byte{0x8c, 0x32, 0x88, 0xfd, 0x5f, 0x44, 0xc8, 0x4c}}
	iidDXGIOutput1   = windows.GUID{Data1: 0x00cddea8, Data2: 0x939b, Data3: 0x4b83, Data4: [8]byte{0xa3, 0x40, 0xa6, 0x85, 0x22, 0x66, 0x66, 0xcc}}
	iidD3D11Texture2 = windows.GUID{Data1: 0x6f15aaf2, Data2: 0xd208, Data3: 0x4e89, Data4: [8]byte{0x9a, 0xb4, 0x48, 0x95, 0x35, 0xd3, 0x4f, 0x9c}}
)

// com is a COM object: a pointer to a pointer to its method table.
type com unsafe.Pointer

// call invokes method idx of the object and returns the HRESULT. The directive
// matters: the arguments are often the addresses of the caller's variables
// (uintptr(unsafe.Pointer(&out))), and without it the variable may stay on a
// stack that the runtime moves before the system call runs, so the callee
// writes into memory that is no longer the variable. With it, such a variable
// lives on the heap until the call returns.
//
//go:uintptrescapes
func call(o com, idx int, args ...uintptr) uint32 {
	vtbl := *(*unsafe.Pointer)(o)
	fn := *(*uintptr)(unsafe.Add(vtbl, idx*int(unsafe.Sizeof(uintptr(0)))))
	r, _, _ := syscall.SyscallN(fn, append([]uintptr{uintptr(o)}, args...)...)
	return lowWord32(r)
}

func failed(hr uint32) bool { return hr&0x80000000 != 0 }

func release(o com) {
	if o != nil {
		call(o, 2)
	}
}

func queryInterface(o com, iid *windows.GUID) (com, error) {
	var out com
	if hr := call(o, 0, uintptr(unsafe.Pointer(iid)), uintptr(unsafe.Pointer(&out))); failed(hr) {
		return nil, fmt.Errorf("QueryInterface: %#x", hr)
	}
	return out, nil
}

type texture2DDesc struct {
	width, height, mips, array, format uint32
	sampleCount, sampleQuality         uint32
	usage, bind, cpu, misc             uint32
}

type mapped struct {
	data       unsafe.Pointer
	rowPitch   uint32
	depthPitch uint32
}

type frameInfo struct {
	lastPresent, lastMouse int64
	accumulated            uint32
	rectsCoalesced         int32
	protected              int32
	pointer                [3]int32 // position x, y, visible
	metadata, pointerShape uint32
}

type outputDesc struct {
	name     [32]uint16
	coords   rect
	attached int32
	rotation uint32
	monitor  uintptr
}

// output is the duplication of one screen.
type output struct {
	desc    com // IDXGIOutput1
	dupl    com // IDXGIOutputDuplication
	staging com // ID3D11Texture2D
	coords  rect
	w, h    int
}

type dxgiCapturer struct {
	mons    []qadirect.Monitor
	device  com
	context com
	outs    []*output
}

func newDXGI() (*dxgiCapturer, error) {
	mons, err := monitors()
	if err != nil {
		return nil, err
	}
	d := &dxgiCapturer{mons: mons}
	if err := d.open(); err != nil {
		_ = d.Close()
		return nil, err
	}
	return d, nil
}

func (d *dxgiCapturer) open() error {
	var dev, ctx com
	var level uint32
	for _, driver := range []uintptr{d3dDriverHardware, d3dDriverWarp} {
		hr, _, _ := procD3D11CreateDev.Call(0, driver, 0, d3d11BGRASupport, 0, 0, d3d11SDKVersion,
			uintptr(unsafe.Pointer(&dev)), uintptr(unsafe.Pointer(&level)), uintptr(unsafe.Pointer(&ctx)))
		if !failed(lowWord32(hr)) {
			break
		}
		dev, ctx = nil, nil
	}
	if dev == nil {
		return errors.New("no graphics device for desktop duplication")
	}
	d.device, d.context = dev, ctx
	dxgiDev, err := queryInterface(dev, &iidDXGIDevice)
	if err != nil {
		return err
	}
	defer release(dxgiDev)
	var adapter com
	if hr := call(dxgiDev, 7, uintptr(unsafe.Pointer(&adapter))); failed(hr) { // GetAdapter
		return fmt.Errorf("GetAdapter: %#x", hr)
	}
	defer release(adapter)
	for i := 0; ; i++ {
		var out com
		if hr := call(adapter, 7, uintptr(i), uintptr(unsafe.Pointer(&out))); failed(hr) { // EnumOutputs
			break
		}
		o, err := d.openOutput(out)
		release(out)
		if err != nil {
			return err
		}
		d.outs = append(d.outs, o)
	}
	// Each screen of the desktop must be one of the adapter's outputs, or the
	// picture would have holes: then GDI is used.
	for _, m := range d.mons {
		if d.outputFor(m) == nil {
			return fmt.Errorf("the screen at %d,%d is on another graphics adapter", m.X, m.Y)
		}
	}
	return nil
}

func (d *dxgiCapturer) outputFor(m qadirect.Monitor) *output {
	for _, o := range d.outs {
		if int(o.coords.left) == m.X && int(o.coords.top) == m.Y && o.w == m.W && o.h == m.H {
			return o
		}
	}
	return nil
}

func (d *dxgiCapturer) openOutput(out com) (*output, error) {
	var desc outputDesc
	if hr := call(out, 7, uintptr(unsafe.Pointer(&desc))); failed(hr) { // GetDesc
		return nil, fmt.Errorf("GetDesc: %#x", hr)
	}
	o1, err := queryInterface(out, &iidDXGIOutput1)
	if err != nil {
		return nil, err
	}
	var dupl com
	if hr := call(o1, 22, uintptr(d.device), uintptr(unsafe.Pointer(&dupl))); failed(hr) { // DuplicateOutput
		release(o1)
		return nil, fmt.Errorf("DuplicateOutput: %#x", hr)
	}
	w, h := int(desc.coords.right-desc.coords.left), int(desc.coords.bottom-desc.coords.top)
	td := texture2DDesc{width: u32(int64(w)), height: u32(int64(h)), mips: 1, array: 1, format: dxgiFormatBGRA,
		sampleCount: 1, usage: d3d11UsageStaging, cpu: d3d11CPURead}
	var tex com
	if hr := call(d.device, 5, uintptr(unsafe.Pointer(&td)), 0, uintptr(unsafe.Pointer(&tex))); failed(hr) { // CreateTexture2D
		release(dupl)
		release(o1)
		return nil, fmt.Errorf("CreateTexture2D: %#x", hr)
	}
	return &output{desc: o1, dupl: dupl, staging: tex, coords: desc.coords, w: w, h: h}, nil
}

func (d *dxgiCapturer) Monitors() ([]qadirect.Monitor, error) { return d.mons, nil }

func (d *dxgiCapturer) Secure() bool { return secureDesktop() }

// Grab copies the screen's new frame, if the driver has one.
func (d *dxgiCapturer) Grab(i int, img *Image) (bool, error) {
	if i < 0 || i >= len(d.mons) {
		return false, errors.New("no such screen")
	}
	o := d.outputFor(d.mons[i])
	if o == nil {
		return false, errors.New("no such screen")
	}
	var info frameInfo
	var res com
	hr := call(o.dupl, 8, 0, uintptr(unsafe.Pointer(&info)), uintptr(unsafe.Pointer(&res))) // AcquireNextFrame
	switch {
	case hr == hrWaitTimeout:
		return false, nil
	case hr == hrAccessLost:
		// The desktop changed (a UAC prompt, a resolution change): the
		// duplication is made again, and while it cannot be the picture
		// stays as it was.
		if err := d.reopen(o); err != nil {
			return false, nil //nolint:nilerr // the secure desktop is on; Secure says so
		}
		return false, nil
	case failed(hr):
		return false, fmt.Errorf("AcquireNextFrame: %#x", hr)
	}
	defer call(o.dupl, 14) // ReleaseFrame
	if res == nil {
		// Only the pointer moved: there is no new desktop image.
		return false, nil
	}
	defer release(res)
	tex, err := queryInterface(res, &iidD3D11Texture2)
	if err != nil {
		return false, err
	}
	defer release(tex)
	// A picture of another size than the staging copy (the screen changed
	// resolution) must not be copied: the driver does not check, and the
	// process would fault. The session ends and says why.
	var td texture2DDesc
	call(tex, 10, uintptr(unsafe.Pointer(&td))) // GetDesc
	if int(td.width) != o.w || int(td.height) != o.h || td.format != dxgiFormatBGRA {
		return false, fmt.Errorf("the screen changed to %dx%d: the sharing must start again", td.width, td.height)
	}
	call(d.context, 47, uintptr(o.staging), uintptr(tex)) // CopyResource
	var m mapped
	if hr := call(d.context, 14, uintptr(o.staging), 0, d3d11MapRead, 0, uintptr(unsafe.Pointer(&m))); failed(hr) { // Map
		return false, fmt.Errorf("mapping the picture: %#x", hr)
	}
	defer call(d.context, 15, uintptr(o.staging), 0) // Unmap
	src := unsafe.Slice((*byte)(m.data), int(m.rowPitch)*o.h)
	for y := range o.h {
		copy(img.Pix[y*img.Stride:y*img.Stride+o.w*4], src[y*int(m.rowPitch):y*int(m.rowPitch)+o.w*4])
	}
	return true, nil
}

// reopen makes the screen's duplication again after the desktop switched.
func (d *dxgiCapturer) reopen(o *output) error {
	release(o.dupl)
	o.dupl = nil
	dupl := com(nil)
	if hr := call(o.desc, 22, uintptr(d.device), uintptr(unsafe.Pointer(&dupl))); failed(hr) {
		return fmt.Errorf("DuplicateOutput: %#x", hr)
	}
	o.dupl = dupl
	return nil
}

func (d *dxgiCapturer) Close() error {
	for _, o := range d.outs {
		release(o.staging)
		release(o.dupl)
		release(o.desc)
	}
	d.outs = nil
	release(d.context)
	release(d.device)
	d.context, d.device = nil, nil
	return nil
}

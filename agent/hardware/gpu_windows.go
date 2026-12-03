//go:build windows

package hardware

import (
	"fmt"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// The display drivers' own GPU temperature (see gpu.go), through gdi32's
// D3DKMT thunks: enumerate the adapters, ask each for its performance data,
// close each. Nothing is installed and nothing is written.

var (
	gdi32                      = windows.NewLazySystemDLL("gdi32.dll")
	procD3DKMTEnumAdapters2    = gdi32.NewProc("D3DKMTEnumAdapters2")
	procD3DKMTQueryAdapterInfo = gdi32.NewProc("D3DKMTQueryAdapterInfo")
	procD3DKMTCloseAdapter     = gdi32.NewProc("D3DKMTCloseAdapter")
)

const (
	// KMTQUERYADAPTERINFOTYPE values.
	kmtqaiAdapterRegistryInfo = 8
	kmtqaiAdapterPerfData     = 62
	maxGPUAdapters            = 16
	// adapterRegistryInfoStringSize is MAX_PATH: the adapter's description is
	// the first of four such strings.
	adapterRegistryInfoStringSize = 260
)

// d3dkmtAdapterInfo is D3DKMT_ADAPTERINFO.
type d3dkmtAdapterInfo struct {
	handle uint32
	_      [8]byte // the adapter's LUID
	_      uint32  // the number of video present sources
	_      uint32  // the precise present regions hint
}

// d3dkmtEnumAdapters2 is D3DKMT_ENUMADAPTERS2.
type d3dkmtEnumAdapters2 struct {
	num      uint32
	adapters *d3dkmtAdapterInfo
}

// d3dkmtQueryAdapterInfo is D3DKMT_QUERYADAPTERINFO.
type d3dkmtQueryAdapterInfo struct {
	handle uint32
	typ    uint32
	data   unsafe.Pointer
	size   uint32
}

// d3dkmtAdapterPerfData is D3DKMT_ADAPTER_PERFDATA.
type d3dkmtAdapterPerfData struct {
	physicalAdapterIndex uint32
	memoryFrequency      uint64
	maxMemoryFrequency   uint64
	maxMemoryFrequencyOC uint64
	memoryBandwidth      uint64
	pcieBandwidth        uint64
	fanRPM               uint32
	power                uint32
	temperature          uint32
	powerStateOverride   uint8
}

func queryAdapter(h uint32, typ uint32, data unsafe.Pointer, size uint32) bool {
	q := d3dkmtQueryAdapterInfo{handle: h, typ: typ, data: data, size: size}
	st, _, _ := procD3DKMTQueryAdapterInfo.Call(uintptr(unsafe.Pointer(&q)))
	return st == 0 // STATUS_SUCCESS
}

// readGPUs returns each display adapter's temperature that its driver gave.
// A step that fails is no reading; the error says which, for the log.
func readGPUs() ([]agentproto.Sensor, error) {
	if err := gdi32.Load(); err != nil {
		return nil, err
	}
	if err := procD3DKMTEnumAdapters2.Find(); err != nil {
		return nil, err
	}
	var e d3dkmtEnumAdapters2
	if st, _, _ := procD3DKMTEnumAdapters2.Call(uintptr(unsafe.Pointer(&e))); st != 0 || e.num == 0 {
		return nil, fmt.Errorf("D3DKMTEnumAdapters2: status 0x%x, %d adapters", st, e.num)
	}
	list := make([]d3dkmtAdapterInfo, min(int(e.num), maxGPUAdapters))
	e.num = uint32(len(list)) //nolint:gosec // at most maxGPUAdapters
	e.adapters = &list[0]
	if st, _, _ := procD3DKMTEnumAdapters2.Call(uintptr(unsafe.Pointer(&e))); st != 0 {
		return nil, fmt.Errorf("D3DKMTEnumAdapters2: status 0x%x", st)
	}
	var out []agentproto.Sensor
	for i := 0; i < int(e.num) && i < len(list); i++ {
		h := list[i].handle
		if h == 0 {
			continue // an entry the call listed but gave no adapter for
		}
		name := fmt.Sprintf("GPU %d", i)
		var reg [4 * 260]uint16
		if queryAdapter(h, kmtqaiAdapterRegistryInfo, unsafe.Pointer(&reg[0]), uint32(unsafe.Sizeof(reg))) {
			if s := windows.UTF16ToString(reg[:adapterRegistryInfoStringSize]); s != "" {
				name = cleanSMB(s)
			}
		}
		var perf d3dkmtAdapterPerfData
		if queryAdapter(h, kmtqaiAdapterPerfData, unsafe.Pointer(&perf), uint32(unsafe.Sizeof(perf))) {
			if s, ok := gpuSensor(name, perf.temperature); ok {
				out = append(out, s)
			}
		}
		closing := struct{ handle uint32 }{h}
		_, _, _ = procD3DKMTCloseAdapter.Call(uintptr(unsafe.Pointer(&closing)))
	}
	return out, nil
}

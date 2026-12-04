//go:build windows

package hardware

import (
	"errors"
	"fmt"
	"runtime"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// The System log's query for the Memory Diagnostic's results (memtest.go), and
// how many are read: only the newest matters.
const (
	memTestQuery     = `*[System[Provider[@Name='Microsoft-Windows-MemoryDiagnostics-Results']]]`
	memTestMaxEvents = 8
)

// wheaMaxEvents bounds how many events one reading counts: a flood of
// corrected errors need not be read to the end to be a flood.
const wheaMaxEvents = 5000

// wheaQuery is the XPath the System log is asked for.
const wheaQuery = `*[System[Provider[@Name='Microsoft-Windows-WHEA-Logger'] and TimeCreated[timediff(@SystemTime) <= 604800000]]]`

var (
	wevtapi       = windows.NewLazySystemDLL("wevtapi.dll")
	procEvtQuery  = wevtapi.NewProc("EvtQuery")
	procEvtNext   = wevtapi.NewProc("EvtNext")
	procEvtRender = wevtapi.NewProc("EvtRender")
	procEvtClose  = wevtapi.NewProc("EvtClose")
)

const (
	evtQueryChannelPath      = 0x1
	evtQueryReverseDirection = 0x200
	evtRenderEventXML        = 1
	errorNoMoreItems         = 259
)

// readWHEA asks the System log for the WHEA events of the last week
// through the Event Log API (wevtapi.dll). A log that cannot be queried is
// unknown, never zero events.
func readWHEA() *agentproto.WHEAReport {
	// A query handle belongs to the thread that made it.
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	events, truncated, err := queryEvents(wheaQuery, wheaMaxEvents)
	if err != nil {
		reason := agentproto.ReasonIOError
		if errors.Is(err, windows.ERROR_ACCESS_DENIED) {
			reason = agentproto.ReasonAccessDenied
		}
		return &agentproto.WHEAReport{Section: agentproto.Section{State: agentproto.FactUnknown, Reason: reason, Detail: shortError(err)}}
	}
	return tallyWHEA(events, truncated)
}

func queryEvents(query string, limit int) ([]wheaEvent, bool, error) {
	path, _ := windows.UTF16PtrFromString("System")
	q, _ := windows.UTF16PtrFromString(query)
	h, _, e := procEvtQuery.Call(0, uintptr(unsafe.Pointer(path)), uintptr(unsafe.Pointer(q)), evtQueryChannelPath|evtQueryReverseDirection)
	if h == 0 {
		return nil, false, e
	}
	defer func() { _, _, _ = procEvtClose.Call(h) }()
	var out []wheaEvent
	for len(out) < limit {
		var batch [64]uintptr
		var n uint32
		ok, _, e := procEvtNext.Call(h, uintptr(len(batch)), uintptr(unsafe.Pointer(&batch[0])), 5000, 0, uintptr(unsafe.Pointer(&n)))
		if ok == 0 {
			if errors.Is(e, windows.Errno(errorNoMoreItems)) {
				return out, false, nil
			}
			return out, false, e
		}
		for _, ev := range batch[:n] {
			if x, err := renderEvent(ev); err == nil {
				out = append(out, x)
			}
			_, _, _ = procEvtClose.Call(ev)
		}
	}
	return out, true, nil
}

// renderEvent renders an event handle as XML and reads it.
func renderEvent(ev uintptr) (wheaEvent, error) {
	var used, props uint32
	_, _, _ = procEvtRender.Call(0, ev, evtRenderEventXML, 0, 0, uintptr(unsafe.Pointer(&used)), uintptr(unsafe.Pointer(&props)))
	if used == 0 || used > 1<<20 {
		return wheaEvent{}, fmt.Errorf("event size %d", used)
	}
	buf := make([]uint16, used/2+1)
	ok, _, e := procEvtRender.Call(0, ev, evtRenderEventXML, uintptr(used), uintptr(unsafe.Pointer(&buf[0])), uintptr(unsafe.Pointer(&used)), uintptr(unsafe.Pointer(&props)))
	if ok == 0 {
		return wheaEvent{}, e
	}
	return parseWHEAEvent([]byte(windows.UTF16ToString(buf)))
}

// readMemTest reads the newest result of the Windows Memory Diagnostic from
// the System log (Microsoft-Windows-MemoryDiagnostics-Results), newest first.
// nil when the log cannot be queried or holds no result.
func readMemTest() *agentproto.MemTestReport {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	events, _, err := queryEvents(memTestQuery, memTestMaxEvents)
	if err != nil {
		return nil
	}
	return memTestFrom(events)
}

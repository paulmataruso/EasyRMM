//go:build windows

package direct

import "unsafe"

var procGetCursorInfo = user32.NewProc("GetCursorInfo")

type cursorInfo struct {
	size   uint32
	flags  uint32
	cursor uintptr
	pos    point
}

// The system's own cursors, and the CSS cursor the viewer shows for each.
var standardCursors = []struct {
	id    uintptr
	shape string
}{
	{32512, "default"}, {32513, "text"}, {32514, "wait"}, {32515, "crosshair"}, {32516, "default"},
	{32642, "nwse-resize"}, {32643, "nesw-resize"}, {32644, "ew-resize"}, {32645, "ns-resize"}, {32646, "move"},
	{32648, "not-allowed"}, {32649, "pointer"}, {32650, "progress"}, {32651, "help"},
}

type winCursor struct{ handles map[uintptr]string }

// NewCursorSource reads the pointer's shape from the system.
func NewCursorSource() CursorSource {
	c := &winCursor{handles: map[uintptr]string{}}
	for _, s := range standardCursors {
		if h, _, _ := procLoadCursorW.Call(0, s.id); h != 0 {
			if _, dup := c.handles[h]; !dup {
				c.handles[h] = s.shape
			}
		}
	}
	return c
}

// Shape is the pointer's shape. A program's own cursor (a drawing tool, a
// game) is shown as the arrow: its picture is not sent.
func (c *winCursor) Shape() string {
	ci := cursorInfo{size: u32(int64(unsafe.Sizeof(cursorInfo{})))}
	if r, _, _ := procGetCursorInfo.Call(uintptr(unsafe.Pointer(&ci))); r == 0 || ci.flags&1 == 0 {
		return "default"
	}
	if s, ok := c.handles[ci.cursor]; ok {
		return s
	}
	return "default"
}

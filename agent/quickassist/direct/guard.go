//go:build windows || linux

package direct

import "sync/atomic"

// screenRect is a rectangle of the desktop, in pixels.
type screenRect struct{ left, top, right, bottom int }

// protected is the rectangle of the bar the user holds the switches on. The
// technician's pointer events are dropped inside it, so only the person at the
// computer can change a switch. The overlay writes it, the injector reads it.
var protected atomic.Pointer[screenRect]

// insideProtected says a point of the desktop lies on the bar.
func insideProtected(x, y int) bool {
	r := protected.Load()
	return r != nil && x >= r.left && x < r.right && y >= r.top && y < r.bottom
}

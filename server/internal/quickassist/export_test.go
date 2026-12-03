package quickassist

import "time"

// SetTouchEvery changes how often a viewer's use of the stream is recorded as
// activity, and returns the function that puts it back.
func SetTouchEvery(d time.Duration) (restore func()) {
	old := touchEvery
	touchEvery = d
	return func() { touchEvery = old }
}

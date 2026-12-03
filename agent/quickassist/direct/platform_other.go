//go:build !windows

package direct

import "errors"

// ErrUnsupported is the answer of a system the engine is not built for; the
// session then uses MeshAgent and says so.
var ErrUnsupported = errors.New("the Direct engine is not built for this system yet")

// NewCapturer is not available off Windows.
func NewCapturer() (Capturer, error) { return nil, ErrUnsupported }

// NewInjector is not available off Windows.
func NewInjector() Injector { return nil }

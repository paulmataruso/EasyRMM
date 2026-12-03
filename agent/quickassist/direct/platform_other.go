//go:build !windows && !linux

package direct

// NewCapturer is not available off Windows.
func NewCapturer() (Capturer, error) { return nil, ErrUnsupported }

// NewInjector is not available off Windows.
func NewInjector() Injector { return nil }

// Platform has nothing here.
func Platform() Extras { return Extras{} }

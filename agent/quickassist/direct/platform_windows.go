//go:build windows

package direct

// NewCapturer is the best capture this computer gives: DXGI desktop
// duplication where it works, GDI where it does not.
func NewCapturer() (Capturer, error) {
	if c, err := newDXGI(); err == nil {
		return c, nil
	}
	return newGDI()
}

// NewInjector is the platform's input injection.
func NewInjector() Injector { return newInjector() }

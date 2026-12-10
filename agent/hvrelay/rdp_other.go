//go:build !windows

package hvrelay

import "errors"

type otherRDP struct{}

// NewWindowsRDP returns a view that reads nothing: only a Windows computer has this setting, so every open is refused.
func NewWindowsRDP() RDPView { return otherRDP{} }

func (otherRDP) Read() (RDPState, error) {
	return RDPState{}, errors.New("this computer is not a Windows computer")
}

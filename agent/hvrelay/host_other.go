//go:build !windows

package hvrelay

import (
	"context"
	"errors"
	"net/netip"
)

// otherHost is the host view of a computer that is not a Windows Hyper-V host: it reads nothing, so every target is refused.
type otherHost struct{}

// NewWindowsHost returns a host view that refuses everything: only Windows hosts run Hyper-V.
func NewWindowsHost() HostView { return otherHost{} }

func (otherHost) Snapshot(context.Context, string) (Snapshot, error) {
	return Snapshot{}, errors.New("this computer is not a Windows Hyper-V host")
}

func (otherHost) Neighbors(context.Context) ([]Neighbor, error) {
	return nil, errors.New("this computer is not a Windows Hyper-V host")
}

func (otherHost) Resolve(context.Context, netip.Addr, netip.Addr) {}

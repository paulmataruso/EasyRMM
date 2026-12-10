//go:build windows

package hvrelay

import (
	"errors"

	"golang.org/x/sys/windows/registry"
)

// rdpTcpKey is the Remote Desktop listener's settings (Microsoft Learn, "Change the Remote Desktop listening port").
const (
	rdpTcpKey  = `SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp`
	tsServerKy = `SYSTEM\CurrentControlSet\Control\Terminal Server`
)

// WindowsRDP reads this computer's registry.
type WindowsRDP struct{}

// NewWindowsRDP returns the Remote Desktop view of this computer.
func NewWindowsRDP() RDPView { return WindowsRDP{} }

// Read returns PortNumber and fDenyTSConnections.
func (WindowsRDP) Read() (RDPState, error) {
	return readRDP(registry.LOCAL_MACHINE, tsServerKy, rdpTcpKey)
}

// readRDP is Read over a root and paths, so a test can point it at a scratch key.
func readRDP(root registry.Key, serverKey, tcpKey string) (RDPState, error) {
	k, err := registry.OpenKey(root, serverKey, registry.QUERY_VALUE)
	if err != nil {
		return RDPState{}, err
	}
	defer k.Close()
	deny, _, err := k.GetIntegerValue("fDenyTSConnections")
	if err != nil {
		if !errors.Is(err, registry.ErrNotExist) {
			return RDPState{}, err
		}
		deny = 1 // absent means off
	}
	t, err := registry.OpenKey(root, tcpKey, registry.QUERY_VALUE)
	if err != nil {
		return RDPState{}, err
	}
	defer t.Close()
	port, _, err := t.GetIntegerValue("PortNumber")
	if err != nil {
		return RDPState{}, err
	}
	if port == 0 || port > maxPortNumber {
		return RDPState{}, errors.New("PortNumber is not a port")
	}
	return RDPState{Port: int(port), Denied: deny != 0}, nil
}

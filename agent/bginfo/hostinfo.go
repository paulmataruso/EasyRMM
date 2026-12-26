package bginfo

import (
	"net"
	"os"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// HostInfo describes this machine for the picture: its name, the addresses
// of its network interfaces that are up (not loopback, not link-local) and
// how long it has been running. osName is the operating system's description.
func HostInfo(osName string) Info {
	name, _ := os.Hostname()
	i := Info{Hostname: name, OS: osName, Uptime: agentproto.FormatUptime(uptime()), Domain: machineDomain()}
	ifs, _ := net.Interfaces()
	for _, ifc := range ifs {
		if ifc.Flags&net.FlagUp == 0 || ifc.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, _ := ifc.Addrs()
		for _, a := range addrs {
			if n, ok := a.(*net.IPNet); ok && !n.IP.IsLinkLocalUnicast() && !n.IP.IsLoopback() && n.IP.To4() != nil {
				i.Addresses = append(i.Addresses, n.IP.String())
			}
		}
	}
	if len(i.Addresses) > 4 {
		i.Addresses = i.Addresses[:4]
	}
	return i
}

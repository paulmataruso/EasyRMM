package capture

import (
	"context"
	"net"
	"os/exec"
	"sort"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Interfaces lists what a capture can use here, and whether the tool is
// present. A missing tcpdump is not an error: the agent installs it when a
// capture starts.
func (m *Manager) Interfaces(ctx context.Context) agentproto.CaptureInterfacesResult {
	if m.goos() == "windows" {
		res := agentproto.CaptureInterfacesResult{Tool: "pktmon"}
		ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
		defer cancel()
		out, err := exec.CommandContext(ctx, m.pktmonPath(), "list").CombinedOutput() //nolint:gosec // pktmon from System32
		list := parsePktmonList(string(out))
		res.Present = err == nil && len(list) > 0
		res.Interfaces = append([]agentproto.CaptureInterface{{ID: "", Name: "All network adapters", Up: true}}, list...)
		return res
	}
	res := agentproto.CaptureInterfacesResult{Tool: "tcpdump", Present: m.Tcpdump != "" || have("tcpdump")}
	res.Interfaces = append(res.Interfaces, agentproto.CaptureInterface{ID: "any", Name: "any", Description: "All interfaces", Up: true})
	ifs, _ := net.Interfaces()
	sort.Slice(ifs, func(i, j int) bool { return ifs[i].Name < ifs[j].Name })
	for _, ifc := range ifs {
		ci := agentproto.CaptureInterface{ID: ifc.Name, Name: ifc.Name, Up: ifc.Flags&net.FlagUp != 0}
		if addrs, err := ifc.Addrs(); err == nil {
			for _, a := range addrs {
				ci.Addresses = append(ci.Addresses, a.String())
			}
		}
		res.Interfaces = append(res.Interfaces, ci)
	}
	return res
}

// InterfacesJob is the native handler of the interface list.
func (m *Manager) InterfacesJob(ctx context.Context, _ []byte) string {
	return agentproto.NativeResult(agentproto.NativeCaptureVersion, m.Interfaces(ctx), "", "")
}

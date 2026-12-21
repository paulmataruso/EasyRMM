// Package access is the Hyper-V module's part of reaching a virtual machine (ADR-0104): console_info, the read-only facts the
// console dialog and the .rdp file need, and the catalog entries of the agent's two native relay actions, relay_open and
// relay_close (agent/hvrelay). The relay's own checks are in the agent, not in these entries; the server's session code
// (server/internal/hyperv/relay) decides who may open one and pushes the job.
package access

import (
	"embed"
	"regexp"
	"time"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

var src = hvlib.Scripts{FS: scriptFS, Pins: pins}

// Native handler names: the agent's hvrelay.NativeOpen and NativeClose.
const (
	NativeRelayOpen  = "hyperv.relay_open"
	NativeRelayClose = "hyperv.relay_close"
)

// streamURL is the agent stream's path the server gives the agent: the relative path of the relay's own session, and a lowercase
// session ID. The server sends no host (the agent dials its own server, and checks only that the path is the relay's).
var streamURL = regexp.MustCompile(`^/api/agent/v1/hyperv/relay/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

// Actions are the access feature's three actions of this package (plan section 10.1).
//
// console_info is a read of the host's own facts. relay_open and relay_close are native and Quick: the agent's relay outlives
// the job, so the job is short.
func Actions() []winmod.Action {
	// Sixty seconds, as the module's other reads that load Hyper-V (vm_get, status): a cold read pays the module import and the
	// first virtualization-namespace query, measured at 12-20 s on a real host, so a 20 s limit timed out the first open.
	info := hvlib.Read(src, "console_info", "Read how to reach a virtual machine's console", 60, rbac.PermHyperVView, hvlib.VMID())
	info.Decode, info.Wait = winmod.Typed[hvaccess.ConsoleInfoResult](), 15*time.Second
	// Stored, so that the server's own check of a guest address (hyperv/relay) finds the host's facts; the dialog reads it first.
	// Two minutes matches the windows the relay trusts a stored read within (hyperv/relay: enhancedFactsMaxAge for the console's
	// enhanced session, and a looser factsMaxAge for a guest address), so a console open that follows a recent read reuses the
	// stored facts instead of paying for a fresh host read it would only use to make the same decision.
	info.Freshness = 2 * time.Minute

	// relay_open starts a connection from the host: its parameters name the session, the VM and (for a guest) the address and
	// port the server chose, and carry the one-time token as a sealed secret. The agent proves the target again whatever these say.
	open := winmod.Action{
		Module: modules.HyperV, Name: "hyperv.relay_open", Label: "Open a relay to a virtual machine", Version: 1,
		Native: NativeRelayOpen,
		Params: []winmod.Param{
			{Name: "sessionId", Type: winmod.GUID, Required: true},
			{Name: "kind", Type: winmod.Enum, Required: true, Values: []string{hvaccess.KindConsole, hvaccess.KindGuestRDP}},
			hvlib.VMID(),
			{Name: "address", Type: winmod.Text, Max: 64},
			{Name: "port", Type: winmod.Int, Min: 1, Max: 65535},
			{Name: "streamUrl", Type: winmod.Text, Required: true, Max: 300, Pattern: streamURL},
			{Name: "token", Type: winmod.Text, Required: true, Secret: true, Min: 16, Max: 256},
			{Name: "tempAccount", Type: winmod.Bool},
			{Name: "hardSeconds", Type: winmod.Int, Min: 60, Max: hvaccess.LimitMaxHoursMax * 3600},
		},
		Permission: rbac.PermHyperVConsole,
		Timeout:    25, Keep: hvlib.ChangeKeep, Changes: true, Invalidates: relayInvalidates, Quick: true, Wait: 15 * time.Second,
		Decode: winmod.Typed[hvaccess.RelayOpenResult](),
	}
	closeRelay := winmod.Action{
		Module: modules.HyperV, Name: "hyperv.relay_close", Label: "Close a relay to a virtual machine", Version: 1,
		Native: NativeRelayClose,
		Params: []winmod.Param{{Name: "sessionId", Type: winmod.GUID, Required: true}},
		// Ending a session needs only the right to have opened it (the server checks the owner or hyperv.manage).
		Permission: rbac.PermHyperVConsole,
		Timeout:    10, Keep: hvlib.ChangeKeep, Changes: true, Invalidates: relayInvalidates, Quick: true, Wait: 15 * time.Second,
		Decode: winmod.Typed[hvaccess.RelayCloseResult](),
	}
	return []winmod.Action{info, open, closeRelay}
}

// relayInvalidates is what a relay job drops of the host's snapshots: only console_info. A relay changes no VM or host
// setting, so the inventory must stay. A Changes action with no Invalidates drops every snapshot of its module, and the
// relay jobs once wiped the inventory after each open and close, so the next open found no VM and answered 404.
var relayInvalidates = []string{"hyperv.console_info"}

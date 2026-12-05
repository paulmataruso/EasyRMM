// Package core is the foundation of ADR-0099's Hyper-V module: the host's status, the inventory and the VM list and
// detail, the VMMS tasks, the host's file browser and the install of the Hyper-V PowerShell tools. Every script is fixed,
// pinned by SHA-256 and gets its parameters on standard input; they are built from src/ by the parent folder's gen.sh.
package core

import (
	"embed"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

var src = hvlib.Scripts{FS: scriptFS, Pins: pins}

// Actions are the foundation's seven actions (ADR-0099 section 4).
//
// When the framework gains winmod.Action's Invalidates, Wait and Quick fields (WP-F), set them here as the catalogue
// says: tools_install drops every snapshot (Invalidates: all) and waits 2 minutes (Wait: hvlib.WaitTier3). The reads
// have no Wait and the module's changes elsewhere never drop status, inventory or health.
func Actions() []winmod.Action {
	status := hvlib.Read(src, "status", "Read the Hyper-V host", 60, rbac.PermHyperVView)
	status.Decode, status.Freshness, status.Schedule = winmod.Typed[Status](), 5*time.Minute, time.Hour

	inventory := hvlib.Read(src, "inventory", "Read every virtual machine", 180, rbac.PermHyperVView)
	inventory.Decode, inventory.Freshness, inventory.Schedule, inventory.CountField = winmod.Typed[Inventory](), 5*time.Minute, time.Hour, "vms"

	// The console shows the page on screen and reads it again every 30 seconds.
	vmList := hvlib.Read(src, "vm_list", "List virtual machines", 120, rbac.PermHyperVView,
		hvlib.After(), hvlib.PageSize(), hvlib.Match(),
		winmod.Param{Name: "state", Type: winmod.Enum, Values: []string{"all", "running", "off", "saved", "paused", "other"}})
	vmList.Decode, vmList.Freshness, vmList.CountField = winmod.Typed[VMPage](), 30*time.Second, "items"

	vmGet := hvlib.Read(src, "vm_get", "Read a virtual machine", 60, rbac.PermHyperVView, hvlib.VMID())
	vmGet.Decode, vmGet.Freshness = winmod.Typed[VM](), time.Minute

	tasks := hvlib.Read(src, "tasks", "Read the Hyper-V tasks", 30, rbac.PermHyperVView)
	tasks.Decode, tasks.Freshness, tasks.CountField = winmod.Typed[Tasks](), time.Minute, "items"

	// Browsing a host's folders is not stored: it is a question of the moment, and it names the host's files.
	browse := hvlib.Read(src, "host_browse", "Browse the host's folders", 60, rbac.PermHyperVManage, hvlib.Path("path", false))
	browse.Decode, browse.CountField = winmod.Typed[Browse](), "items"

	install := hvlib.DeviceSubject(hvlib.Tier3(src, "tools_install", "Install the Hyper-V PowerShell tools", 900, rbac.PermHyperVManage, "device", hvlib.Device()))
	install.Decode = winmod.Typed[ToolsInstalled]()

	return []winmod.Action{status, inventory, vmList, vmGet, tasks, browse, install}
}

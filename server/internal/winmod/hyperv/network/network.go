// Package network is ADR-0099's virtual switches and a VM's adapters (WP-N): list, create, change and remove a private or
// internal switch, and add, remove and change a VM's network adapter. Every action finds its switch, VM and adapter by ID.
//
// An External switch binds a physical adapter and shares it with the host, so a change of one can cut the host off its own network.
// The four plain switch actions (switch_create, switch_set, switch_remove and the adapters' own) never touch one: they refuse an External
// switch and make no External one. External switches have three actions of their own (WP-X, external.go): switch_external_create,
// switch_external_set and switch_external_remove. Each is a hostrun Change client (winmod/hostrun/src/change.txt): it refuses what would
// cut the host off (a teamed adapter, a VLAN or DHCP address, a host reached over the adapter being moved, a cluster node) before
// anything happens, arms a SYSTEM task that puts the switch back unless the change is kept, changes the switch, and reports. Only
// those three scripts, built from a body that starts with "# @change", may name an External switch, an adapter or the sharing with
// the host.
package network

import (
	"embed"
	"regexp"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

var src = hvlib.Scripts{FS: scriptFS, Pins: pins}

// drops is what a switch or adapter change makes stale: the switch list, the VM's detail and the VM list (its MAC addresses). Never the
// inventory or the status, which the cluster guard and the alerts read.
var drops = []string{"hyperv.switch_list", "hyperv.vm_get", "hyperv.vm_list"}

// auditFields are the values a change keeps for a manual restore.
var auditFields = []string{"old", "new"}

// notesMax is the longest note a switch takes here. Hyper-V allows more; the list cuts what it reads.
const notesMax = 256

// switchTypes are the kinds the plain switch actions make and change to. External has its own actions (external.go).
var switchTypes = []string{"internal", "private"}

var macDigits = regexp.MustCompile(`^[0-9a-fA-F]{12}$`)

// CheckMAC refuses a static MAC address that is not twelve hex digits (with - or : between pairs allowed), is all zeros or has the
// multicast bit set (Hyper-V refuses it, and it could not be a station's own address).
func CheckMAC(s string) string {
	d := strings.NewReplacer("-", "", ":", "").Replace(s)
	if !macDigits.MatchString(d) {
		return "Use twelve hexadecimal digits, such as 00:15:5D:01:02:03."
	}
	if hexVal(d[1])&1 == 1 { // the low bit of the first byte is the multicast bit
		return "A multicast address (an odd first byte) cannot belong to a virtual machine."
	}
	if strings.Trim(d, "0") == "" {
		return "The address must not be all zeros."
	}
	return ""
}

func hexVal(c byte) int {
	switch {
	case c >= '0' && c <= '9':
		return int(c - '0')
	case c >= 'a' && c <= 'f':
		return int(c-'a') + 10
	}
	return int(c-'A') + 10
}

func existingName(name string) winmod.Param {
	return winmod.Param{Name: name, Type: winmod.Text, Required: true, Min: 1, Max: 100}
}

func optionalNewName(name string) winmod.Param {
	p := hvlib.NewName(name)
	p.Required = false
	return p
}

func notes() winmod.Param {
	return winmod.Param{Name: "notes", Type: winmod.Text, Max: notesMax, AllowEmpty: true}
}

func switchID() winmod.Param {
	return winmod.Param{Name: "switchId", Type: winmod.GUID, Required: true}
}
func optionalSwitchID() winmod.Param {
	return winmod.Param{Name: "switchId", Type: winmod.GUID}
}
func adapterID() winmod.Param {
	return winmod.Param{Name: "adapterId", Type: winmod.GUID, Required: true}
}

func present(p map[string]any, name string) bool {
	_, ok := p[name]
	return ok
}

// NicSetAction changes a network adapter; the server's gate checks a clustered virtual machine's switch change.
const NicSetAction = "hyperv.vm_nic_set"

// Actions are the package's ten actions: the seven of ADR-0099 section 4 and the three external-switch actions of WP-X.
func Actions() []winmod.Action {
	list := hvlib.Read(src, "switch_list", "List virtual switches", 60, rbac.PermHyperVView)
	list.Decode, list.Freshness, list.CountField = winmod.Typed[SwitchList](), 30*time.Second, "switches"

	change := func(a winmod.Action, tier3 bool) winmod.Action {
		a.Invalidates, a.AuditFromResult, a.Wait = drops, auditFields, hvlib.WaitChange
		if tier3 {
			a.Wait = hvlib.WaitTier3
		}
		return a
	}
	nic := func(a winmod.Action) winmod.Action {
		a = change(a, false)
		a.Decode, a.Guard = winmod.Typed[NicChanged](), hvlib.GuardNotClustered
		return a
	}
	sw := func(a winmod.Action, tier3 bool) winmod.Action {
		a = change(a, tier3)
		a.Decode = winmod.Typed[SwitchChanged]()
		return a
	}
	vm := []winmod.Param{hvlib.VMID(), hvlib.VMName()}
	with := func(base []winmod.Param, more ...winmod.Param) []winmod.Param {
		return append(append([]winmod.Param{}, base...), more...)
	}
	manage := rbac.PermHyperVManage

	create := sw(hvlib.Change(src, "switch_create", "Create a virtual switch", 120, manage,
		hvlib.NewName("name"), winmod.Param{Name: "switchType", Type: winmod.Enum, Required: true, Values: switchTypes}, notes()), false)

	set := sw(hvlib.Tier2(src, "switch_set", "Change a virtual switch", 120, manage, "switchName",
		switchID(), existingName("switchName"), optionalNewName("newName"), notes(),
		winmod.Param{Name: "switchType", Type: winmod.Enum, Values: switchTypes}), false)
	set.Check = checkSwitchSet

	remove := sw(hvlib.Tier3(src, "switch_remove", "Remove a virtual switch", 120, rbac.PermHyperVDestroy, "switchName",
		switchID(), existingName("switchName")), true)

	add := nic(hvlib.Tier2(src, "vm_nic_add", "Add a network adapter", 120, manage, "vmName",
		with(vm, optionalSwitchID(), optionalNewName("adapterName"))...))

	rm := nic(hvlib.Tier2(src, "vm_nic_remove", "Remove a network adapter", 120, manage, "vmName", with(vm, adapterID())...))

	setNic := nic(hvlib.Tier2(src, "vm_nic_set", "Change a network adapter", 120, manage, "vmName",
		with(vm, adapterID(), optionalSwitchID(),
			winmod.Param{Name: "disconnect", Type: winmod.Bool},
			winmod.Param{Name: "vlanMode", Type: winmod.Enum, Values: []string{"untagged", "access"}},
			winmod.Param{Name: "vlanId", Type: winmod.Int, Min: 1, Max: 4094},
			winmod.Param{Name: "macMode", Type: winmod.Enum, Values: []string{"dynamic", "static"}},
			winmod.Param{Name: "mac", Type: winmod.Text, Min: 12, Max: 17, Check: CheckMAC},
			winmod.Param{Name: "macSpoofing", Type: winmod.Bool},
			winmod.Param{Name: "dhcpGuard", Type: winmod.Bool},
			winmod.Param{Name: "routerGuard", Type: winmod.Bool},
			winmod.Param{Name: "clusterMonitored", Type: winmod.Bool})...))
	setNic.Check = checkNicSet
	// The gate looks at a switch change of a clustered virtual machine: every node must have the switch.
	setNic.Gated = true
	setNic.Guard = func(look winmod.SnapshotLookup, params map[string]any) error {
		if ClusterNicOnly("hyperv.vm_nic_set", params) {
			return nil
		}
		return hvlib.GuardNotClustered(look, params)
	}

	return []winmod.Action{list, create, set, remove, add, rm, setNic, externalCreate(), externalSet(), externalRemove()}
}

// ClusterNicOnly says the request changes only what is changed on a clustered virtual machine's adapter: "protected
// network", which is the cluster's own setting, and the switch it is connected to (ADR-0115 section 7).
func ClusterNicOnly(action string, p map[string]any) bool {
	if action != "hyperv.vm_nic_set" || (!present(p, "clusterMonitored") && !present(p, "switchId")) {
		return false
	}
	for _, other := range []string{"disconnect", "vlanMode", "vlanId", "macMode", "mac", "macSpoofing", "dhcpGuard", "routerGuard"} {
		if present(p, other) {
			return false
		}
	}
	return true
}

// checkSwitchSet refuses a change that changes nothing, which is a request that was built wrong.
func checkSwitchSet(p map[string]any) error {
	if !present(p, "newName") && !present(p, "notes") && !present(p, "switchType") {
		return apperr.Invalid("params.newName", "Give a new name, new notes or a new type.")
	}
	return nil
}

// checkNicSet holds the combinations of an adapter change that the fields alone cannot: a connection and a disconnection together, a
// VLAN without its number, an untagged adapter with one, a static address without it, and the address with a dynamic one.
func checkNicSet(p map[string]any) error {
	f := apperr.Fields{}
	connects, disconnects := present(p, "switchId"), p["disconnect"] == true
	f.Check(!connects || !disconnects, "params.disconnect", "Connect to a switch or disconnect, not both.")
	mode, _ := p["vlanMode"].(string)
	f.Check(mode != "access" || present(p, "vlanId"), "params.vlanId", "An access VLAN needs its number (1 to 4094).")
	f.Check(mode == "access" || !present(p, "vlanId"), "params.vlanId", "Only an access VLAN has a number.")
	mm, _ := p["macMode"].(string)
	f.Check(mm != "static" || present(p, "mac"), "params.mac", "A static address needs the address.")
	f.Check(mm == "static" || !present(p, "mac"), "params.mac", "Only a static address has the address.")
	changes := connects || disconnects || present(p, "vlanMode") || present(p, "macMode") ||
		present(p, "macSpoofing") || present(p, "dhcpGuard") || present(p, "routerGuard") || present(p, "clusterMonitored")
	f.Check(changes, "params.switchId", "Nothing to change was given.")
	return f.Err()
}

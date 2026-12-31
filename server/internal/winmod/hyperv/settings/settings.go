// Package settings is ADR-0099's VM settings work package (WP-SET): the settings of a virtual machine (general, processor, memory,
// firmware, TPM, configuration version), its integration services and resource metering. Every action finds its VM by ID, refuses a
// clustered or shielded VM (here from the stored inventory, and again in the script), changes only what the request names, and
// answers with the VM's row and the values before and after as text (the audit copies them).
//
// These are single Hyper-V calls: no operation, no runner and no opId. A change that fails leaves the old value, because each cmdlet
// is atomic; the script reads the VM again and returns the row. Which settings Hyper-V allows while the VM runs is Hyper-V's own
// answer: the script tries, and its invalid-state answer becomes vm_must_be_off. The console disables the fields from settings/liveRules.ts.
package settings

import (
	"embed"
	"regexp"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

var src = hvlib.Scripts{FS: scriptFS, Pins: pins}

// A setting change makes the VM's own reads stale: the list, the VM's detail and the tasks. Never the inventory or the status.
var drops = []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks"}

// Turning the TPM on or off also makes the VM's TPM read stale (the guardian package's vm_tpm_status, which the destination check reads).
var tpmDrops = []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks", "hyperv.vm_tpm_status"}

// Memory is counted in MiB on the wire: a byte count of a large host does not fit the framework's 32-bit whole numbers.
const (
	minStartupMiB = 32
	maxMemoryMiB  = 12 * 1024 * 1024 // 12 TiB, Hyper-V's own limit for a generation 2 VM
)

// Enums of the settings; the values are the names of the PowerShell enums in snake case, as vm_get reports them.
var (
	startActions    = []string{"nothing", "start_if_running", "start"}
	stopActions     = []string{"save", "turn_off", "shut_down"}
	checkpointTypes = []string{"disabled", "production", "production_only", "standard"}
	secureTemplates = []string{"MicrosoftWindows", "MicrosoftUEFICertificateAuthority", "OpenSourceShieldedVM"}
	meteringModes   = []string{"enable", "disable", "reset"}
)

// bootOrderPattern is the new order of the boot entries as the positions of the current order: "2,0,1" puts the third entry first.
var bootOrderPattern = regexp.MustCompile(`^[0-9]{1,2}(,[0-9]{1,2}){0,15}$`)

func opt(p winmod.Param) winmod.Param { p.Required = false; return p }

func intParam(name string, min, max int) winmod.Param {
	return winmod.Param{Name: name, Type: winmod.Int, Min: min, Max: max}
}

func boolParam(name string) winmod.Param { return winmod.Param{Name: name, Type: winmod.Bool} }

func enumParam(name string, values []string) winmod.Param {
	return winmod.Param{Name: name, Type: winmod.Enum, Values: values}
}

// noteMarker is what creation leaves in the notes of a half-made VM; a person may not write it by hand.
const noteMarker = "EasyRMM:creating:"

func newNotes() winmod.Param {
	return winmod.Param{Name: "notes", Type: winmod.Text, AllowEmpty: true, Max: 4000, Check: func(s string) string {
		if strings.HasPrefix(s, noteMarker) {
			return "These notes start with a marker that EasyRMM keeps for a virtual machine whose creation was interrupted."
		}
		return ""
	}}
}

// atLeastOne refuses a request that names a VM and no field to change.
func atLeastOne(fields ...string) func(map[string]any) error {
	return func(p map[string]any) error {
		for _, f := range fields {
			if _, ok := p[f]; ok {
				return nil
			}
		}
		return apperr.Invalid("params", "Name at least one setting to change.")
	}
}

// checkMemory is the rule Hyper-V holds: sizes in multiples of 2 MiB, and minimum <= startup <= maximum among the values the request
// names. The script checks the whole set again against the VM's current values (memory_rule).
func checkMemory(p map[string]any) error {
	if err := atLeastOne("dynamic", "startupMb", "minimumMb", "maximumMb", "buffer", "priority")(p); err != nil {
		return err
	}
	vals := map[string]int64{}
	for _, k := range []string{"startupMb", "minimumMb", "maximumMb"} {
		v, ok := p[k].(int64)
		if !ok {
			continue
		}
		if v%2 != 0 {
			return apperr.Invalid("params."+k, "The memory size must be a multiple of 2 MiB.")
		}
		vals[k] = v
	}
	lo, hasLo := vals["minimumMb"]
	hi, hasHi := vals["maximumMb"]
	st, hasSt := vals["startupMb"]
	switch {
	case hasLo && hasHi && lo > hi:
		return apperr.Invalid("params.minimumMb", "The minimum memory must not be larger than the maximum.")
	case hasLo && hasSt && lo > st:
		return apperr.Invalid("params.minimumMb", "The minimum memory must not be larger than the startup memory.")
	case hasSt && hasHi && st > hi:
		return apperr.Invalid("params.startupMb", "The startup memory must not be larger than the maximum.")
	}
	return nil
}

// Actions are the package's nine actions (ADR-0099 section 4, WP-SET).
func Actions() []winmod.Action {
	vm := []winmod.Param{hvlib.VMID(), hvlib.VMName()}
	with := func(extra ...winmod.Param) []winmod.Param { return append(append([]winmod.Param{}, vm...), extra...) }
	finish := func(a winmod.Action, tier3 bool) winmod.Action {
		a.Decode, a.Guard, a.Invalidates = winmod.Typed[hvlib.Changed](), hvlib.GuardNotClustered, drops
		a.AuditFromResult = []string{"old", "new"}
		a.Wait = hvlib.WaitChange
		if tier3 {
			a.Wait = hvlib.WaitTier3
		}
		return a
	}
	manage, destroy := rbac.PermHyperVManage, rbac.PermHyperVDestroy

	general := finish(hvlib.Tier2(src, "vm_set_general", "Change a virtual machine's general settings", 120, manage, "vmName", with(
		opt(hvlib.NewName("newName")), newNotes(),
		enumParam("autoStartAction", startActions), intParam("autoStartDelay", 0, 86400), enumParam("autoStopAction", stopActions),
		enumParam("checkpointType", checkpointTypes), boolParam("autoCheckpoints"))...), false)
	general.Check = atLeastOne("newName", "notes", "autoStartAction", "autoStartDelay", "autoStopAction", "checkpointType", "autoCheckpoints")
	// A request that renames (newName) is refused by the server while an operation is open on the VM: the operation knows it by name.
	general.Gated = true

	processor := finish(hvlib.Tier2(src, "vm_set_processor", "Change a virtual machine's processor", 120, manage, "vmName", with(
		intParam("count", 1, 240), intParam("reserve", 0, 100), intParam("maximum", 1, 100), intParam("weight", 1, 10000),
		boolParam("compatibility"), boolParam("nested"))...), false)
	processor.Check = atLeastOne("count", "reserve", "maximum", "weight", "compatibility", "nested")

	memory := finish(hvlib.Tier2(src, "vm_set_memory", "Change a virtual machine's memory", 120, manage, "vmName", with(
		boolParam("dynamic"), intParam("startupMb", minStartupMiB, maxMemoryMiB), intParam("minimumMb", minStartupMiB, maxMemoryMiB),
		intParam("maximumMb", minStartupMiB, maxMemoryMiB), intParam("buffer", 5, 2000), intParam("priority", 0, 100))...), false)
	memory.Check = checkMemory

	firmware := finish(hvlib.Tier2(src, "vm_set_firmware", "Change a virtual machine's firmware", 120, manage, "vmName", with(
		boolParam("secureBoot"), enumParam("template", secureTemplates),
		winmod.Param{Name: "bootOrder", Type: winmod.Text, Max: 60, Pattern: bootOrderPattern})...), false)
	firmware.Check = atLeastOne("secureBoot", "template", "bootOrder")

	tpmOn := finish(hvlib.Tier2(src, "vm_tpm_enable", "Turn on a virtual machine's TPM", 120, manage, "vmName", vm...), false)
	tpmOff := finish(hvlib.Tier3(src, "vm_tpm_disable", "Turn off a virtual machine's TPM", 120, destroy, "vmName", vm...), true)
	tpmOn.Invalidates, tpmOff.Invalidates = tpmDrops, tpmDrops
	upgrade := finish(hvlib.Tier3(src, "vm_upgrade_version", "Upgrade a virtual machine's configuration version", 300, destroy, "vmName", vm...), true)

	integ := finish(hvlib.Tier2(src, "vm_integration_set", "Turn an integration service on or off", 60, manage, "vmName", with(
		winmod.Param{Name: "serviceId", Type: winmod.GUID, Required: true}, winmod.Param{Name: "enabled", Type: winmod.Bool, Required: true})...), false)

	metering := finish(hvlib.Change(src, "vm_metering_set", "Change a virtual machine's resource metering", 60, manage, with(
		winmod.Param{Name: "mode", Type: winmod.Enum, Values: meteringModes, Required: true})...), false)

	return []winmod.Action{general, processor, memory, firmware, tpmOn, tpmOff, upgrade, integ, metering}
}

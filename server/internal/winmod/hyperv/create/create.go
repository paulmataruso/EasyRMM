// Package create is ADR-0099's create virtual machine work package (WP-C): the VM wizard's one action. hyperv.vm_create starts a runner
// operation of kind "create" (contract section 6.6): the disk is written to a staging folder and promoted, the virtual machine is made
// with a marker in its notes, the marker is cleared, and the machine is started if it was asked for. The script answers as soon as the
// runner has taken the operation; the rest is followed in Tasks.
package create

import (
	"embed"
	"encoding/json"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

var src = hvlib.Scripts{FS: scriptFS, Pins: pins}

// Kind is the operation kind of a create (contract section 6.6).
const Kind = "create"

// drops are the snapshots a new virtual machine makes stale. The disk and switch lists join when their packages land (F1).
var drops = []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks"}

const (
	gib = int64(1) << 30
	// MaxDiskGB is the largest virtual disk: 64 TiB, the VHDX limit.
	MaxDiskGB = 65536
	// minMemoryMB is Hyper-V's smallest startup and minimum memory.
	minMemoryMB = 32
	// maxMemoryMB is 12 TiB, Hyper-V's limit.
	maxMemoryMB = 12 * 1024 * 1024
)

func enum(name string, values ...string) winmod.Param {
	return winmod.Param{Name: name, Type: winmod.Enum, Values: values}
}

func number(name string, lo, hi int, required bool) winmod.Param {
	return winmod.Param{Name: name, Type: winmod.Int, Min: lo, Max: hi, Required: required}
}

func flag(name string) winmod.Param { return winmod.Param{Name: name, Type: winmod.Bool} }

// params are the request's parameters. Sizes are whole mebibytes and gibibytes (a parameter is a 32-bit number, so bytes do not fit),
// and the plan's memory object is four flat parameters.
func params() []winmod.Param {
	return []winmod.Param{
		hvlib.OpID(true),
		hvlib.NewName("name"),
		number("generation", 1, 2, true),
		hvlib.Path("path", false),
		number("cpuCount", 1, 240, true),
		flag("memoryDynamic"),
		number("memoryStartupMB", minMemoryMB, maxMemoryMB, true),
		number("memoryMinMB", minMemoryMB, maxMemoryMB, false),
		number("memoryMaxMB", minMemoryMB, maxMemoryMB, false),
		{Name: "diskMode", Type: winmod.Enum, Required: true, Values: []string{"none", "new", "existing", "differencing", "copy"}},
		enum("diskType", "dynamic", "fixed"),
		hvlib.Path("diskPath", false),
		number("diskSizeGB", 1, MaxDiskGB, false),
		hvlib.Path("parentPath", false),
		hvlib.Path("sourcePath", false),
		{Name: "switchId", Type: winmod.GUID},
		number("vlanId", 0, 4094, false),
		hvlib.Path("isoPath", false),
		flag("secureBoot"),
		enum("secureBootTemplate", "MicrosoftWindows", "MicrosoftUEFICertificateAuthority", "OpenSourceShieldedVM"),
		flag("tpm"),
		enum("autoStartAction", "nothing", "start_if_running", "start"),
		number("autoStartDelay", 0, 3600, false),
		enum("autoStopAction", "save", "turn_off", "shut_down"),
		enum("checkpointType", "disabled", "production", "production_only", "standard"),
		flag("start"),
	}
}

func text(p map[string]any, k string) string { s, _ := p[k].(string); return s }
func on(p map[string]any, k string) bool     { b, _ := p[k].(bool); return b }

// num reads a whole number. The parameters' check sees int64 values; the operation gate decodes the same parameters with
// json.Number before it calls Reserve, so both are read.
func num(p map[string]any, k string) int64 {
	switch v := p[k].(type) {
	case int64:
		return v
	case json.Number:
		n, _ := v.Int64()
		return n
	}
	return 0
}

func ext(path string) string {
	i := strings.LastIndex(path, ".")
	if i < 0 || strings.LastIndex(path, "\\") > i {
		return ""
	}
	return strings.ToLower(path[i:])
}

// check is the server's own check of a request, after the parameters' bounds (ADR-0099 section 4, WP-C): the script checks the same
// again on the computer, where it also knows what is there.
func check(p map[string]any) error {
	f := apperr.Fields{}
	gen := num(p, "generation")
	startup := num(p, "memoryStartupMB")
	f.Check(startup%2 == 0, "memoryStartupMB", "Memory is a multiple of 2 MB.")
	if on(p, "memoryDynamic") {
		lo, hi := num(p, "memoryMinMB"), num(p, "memoryMaxMB")
		_, hasLo := p["memoryMinMB"]
		_, hasHi := p["memoryMaxMB"]
		f.Check(hasLo, "memoryMinMB", "Dynamic memory needs a minimum.")
		f.Check(hasHi, "memoryMaxMB", "Dynamic memory needs a maximum.")
		if hasLo && hasHi {
			f.Check(lo%2 == 0, "memoryMinMB", "Memory is a multiple of 2 MB.")
			f.Check(hi%2 == 0, "memoryMaxMB", "Memory is a multiple of 2 MB.")
			f.Check(lo <= startup, "memoryMinMB", "The minimum must not be above the startup memory.")
			f.Check(startup <= hi, "memoryMaxMB", "The maximum must not be below the startup memory.")
		}
	}

	switch text(p, "diskMode") {
	case "new":
		f.Check(num(p, "diskSizeGB") > 0, "diskSizeGB", "Give the size of the new disk.")
		f.Check(text(p, "diskType") != "", "diskType", "Choose dynamic or fixed.")
	case "existing":
		f.Check(text(p, "diskPath") != "", "diskPath", "Choose the disk file.")
	case "differencing":
		f.Check(text(p, "parentPath") != "", "parentPath", "Choose the parent disk.")
	case "copy":
		f.Check(text(p, "sourcePath") != "", "sourcePath", "Choose the disk to copy.")
	}
	for _, k := range []string{"diskPath", "parentPath", "sourcePath"} {
		if v := text(p, k); v != "" {
			f.Check(ext(v) == ".vhdx" || ext(v) == ".vhd", k, "This must be a .vhdx or .vhd file.")
		}
	}
	if v := text(p, "isoPath"); v != "" {
		f.Check(ext(v) == ".iso", "isoPath", "This must be an .iso file.")
	}
	if err := f.Err(); err != nil {
		return err
	}

	if gen == 1 && (on(p, "secureBoot") || on(p, "tpm")) {
		return apperr.Conflict("not_supported", "Secure Boot and a virtual TPM need a generation 2 virtual machine.")
	}
	if gen == 2 {
		for _, k := range []string{"diskPath", "parentPath", "sourcePath"} {
			if ext(text(p, k)) == ".vhd" {
				return apperr.Conflict("not_supported", "A generation 2 virtual machine needs a .vhdx disk.")
			}
		}
	}
	return nil
}

// reserve is what the request will write: a fixed disk's whole size, on the volume of the disk, or of the VM's folder when the disk
// has no path of its own. A copied disk's size is not known to the server; the script reads it and checks the space itself.
func reserve(p map[string]any) []winmod.Reservation {
	if text(p, "diskMode") != "new" || text(p, "diskType") != "fixed" {
		return nil
	}
	where := text(p, "diskPath")
	if where == "" {
		where = text(p, "path")
	}
	return hvlib.ReserveOn(where, num(p, "diskSizeGB")*gib)
}

// Actions is the package's catalog entry: one action, a tier 1 change with an operation behind it.
func Actions() []winmod.Action {
	a := hvlib.Change(src, "vm_create", "Create a virtual machine", 600, rbac.PermHyperVManage, params()...)
	a.Decode, a.Wait, a.Invalidates = winmod.Typed[Started](), hvlib.WaitChange, drops
	a.Operation, a.Reserve, a.Check = Kind, reserve, check
	a.AuditFromResult = []string{"opId", "state"}
	return []winmod.Action{a}
}

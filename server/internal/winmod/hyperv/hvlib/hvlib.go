// Package hvlib is what every Hyper-V sub-package of ADR-0099 shares: the constructors that make a catalog entry of a
// tier, the parameter types and their checks (names, paths, pages), the guard that refuses a change to a clustered VM, the
// keep and wait constants, and the result types more than one package reads. The PowerShell side is in src/ (head.txt and
// lib.txt), which the sibling gen.sh puts in front of every body. src/lib.txt is frozen once the walking skeleton is proven.
package hvlib

import (
	"encoding/json"
	"fmt"
	"io/fs"
	"regexp"
	"strings"
	"time"
	"unicode"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Retention and queue times (ADR-0099 sections 3 and 4). The Wait values are what each tier asks of a framework that can
// expire a queued run (winmod.Action.Wait, ADR-0099's framework package); they are set on the actions where it exists.
const (
	ReadKeep      = time.Hour
	ChangeKeep    = 7 * 24 * time.Hour
	SensitiveKeep = 5 * time.Minute

	WaitChange  = 5 * time.Minute
	WaitTier3   = 2 * time.Minute
	WaitConsole = 15 * time.Second

	// MaxPage is the most rows of a list a request may ask for; DefaultPage is what it gets by default.
	MaxPage     = 100
	DefaultPage = 50
	// PageBytes is where a page of rows is cut so the whole result stays under winmod.MaxResultBytes.
	PageBytes = 58000
	// AuditTextMax is the longest old or new value a change result carries, as text.
	AuditTextMax = 3900
	// InventoryMaxAge is how old the stored inventory may be for the server's cluster guard to trust it.
	InventoryMaxAge = 2 * time.Hour
)

// Scripts is where a package's generated scripts and their pins are.
type Scripts struct {
	FS   fs.ReadFileFS
	Pins map[string]string
}

func (s Scripts) script(file string) string {
	b, err := s.FS.ReadFile("scripts/" + file + ".ps1")
	if err != nil {
		panic(fmt.Sprintf("hyperv: no script %q", file))
	}
	return string(b)
}

func (s Scripts) entry(name, label string, timeout int, perm rbac.Permission, params []winmod.Param) winmod.Action {
	return winmod.Action{
		Module: modules.HyperV, Name: "hyperv." + name, Label: label, Version: 1,
		Script: s.script(name), ScriptSHA256: s.Pins[name], Params: params,
		Permission: perm, Timeout: timeout, Keep: ReadKeep,
	}
}

// Read is a read: no confirmation, no step-up, kept an hour. The caller sets Decode, and Freshness or Schedule where
// the catalog says so.
func Read(s Scripts, name, label string, timeout int, perm rbac.Permission, params ...winmod.Param) winmod.Action {
	return s.entry(name, label, timeout, perm, params)
}

// Change is tier 1: a routine change, no confirmation.
func Change(s Scripts, name, label string, timeout int, perm rbac.Permission, params ...winmod.Param) winmod.Action {
	a := s.entry(name, label, timeout, perm, params)
	a.Keep, a.Changes = ChangeKeep, true
	return a
}

// Tier2 is a change confirmed by typing "<action>:<subject>", where subject names a parameter.
func Tier2(s Scripts, name, label string, timeout int, perm rbac.Permission, subject string, params ...winmod.Param) winmod.Action {
	a := Change(s, name, label, timeout, perm, params...)
	a.Confirm, a.Subject = true, subject
	return a
}

// Tier3 is a destroying change: the typed confirmation and a step-up.
func Tier3(s Scripts, name, label string, timeout int, perm rbac.Permission, subject string, params ...winmod.Param) winmod.Action {
	a := Change(s, name, label, timeout, perm, params...)
	a.Destructive, a.Subject = true, subject
	return a
}

// DeviceSubject makes the action's confirmation subject the computer's name (host settings, service restart, tools install).
func DeviceSubject(a winmod.Action) winmod.Action {
	a.Subject, a.SubjectIsDeviceName = "device", true
	return a
}

// ---- parameters ----

// VMID is a VM's ID: every VM action finds its VM by it, never by name.
func VMID() winmod.Param { return winmod.Param{Name: "vmId", Type: winmod.GUID, Required: true} }

// VMName is the name of an existing VM, the confirmation's subject. The script finds the VM by ID and refuses vm_renamed
// when its name is no longer this one.
func VMName() winmod.Param {
	return winmod.Param{Name: "vmName", Type: winmod.Text, Required: true, Min: 1, Max: 100, Check: checkExistingName}
}

// Device is the computer's name, for an action whose subject is the computer.
func Device() winmod.Param {
	return winmod.Param{Name: "device", Type: winmod.Name, Required: true, Max: 64}
}

// NewName is the name of an object about to be created or renamed (VM, switch, checkpoint).
func NewName(name string) winmod.Param {
	return winmod.Param{Name: name, Type: winmod.Text, Required: true, Min: 1, Max: 100, Check: CheckNewName}
}

// Path is a local path that Test-HostPath will check again on the computer.
func Path(name string, required bool) winmod.Param {
	return winmod.Param{Name: name, Type: winmod.Text, Required: required, Min: 3, Max: 260, Check: CheckPath}
}

// OpID is the idempotency key of an operation (ADR-0099 section 1b.3): the console makes it when a dialog opens and a new one after
// any refusal; the same opId never starts the work twice. An action that starts an operation takes it as required once the
// server's operation gate sends it (the console sends it from then on).
func OpID(required bool) winmod.Param {
	return winmod.Param{Name: "opId", Type: winmod.GUID, Required: required}
}

// Epoch is the record's epoch that a Resume, Roll back or Close carries; the host refuses stale_request when it is not the
// journal entry's current one (contract section 6.3).
func Epoch(required bool) winmod.Param {
	return winmod.Param{Name: "epoch", Type: winmod.Int, Required: required, Min: 1, Max: 1 << 30}
}

// Paging parameters of a list.
func After() winmod.Param {
	return winmod.Param{Name: "after", Type: winmod.Text, Max: 200, Pattern: cursorPattern}
}
func PageSize() winmod.Param {
	return winmod.Param{Name: "pageSize", Type: winmod.Int, Min: 1, Max: MaxPage}
}
func Match() winmod.Param { return winmod.Param{Name: "match", Type: winmod.Text, Max: 64} }

// cursorPattern is "<id>|<name>" of the last row of the page before.
var cursorPattern = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\|.{0,150}$`)

// ---- checks ----

const (
	newNameForbidden = "*?[]`\\/:\"<>|"
	pathForbidden    = "*?[]`/<>\"|"
)

var shortName = regexp.MustCompile(`~[0-9]`)

func checkExistingName(s string) string {
	if s != strings.TrimSpace(s) {
		return "This has a space at the start or the end."
	}
	return ""
}

// CheckNewName refuses what a cmdlet could read as a wildcard or a path, and a name with a space at either end: *, ?, [, ],
// backtick, backslash, slash, colon, quote, <, >, | and control characters.
func CheckNewName(s string) string {
	switch {
	case s != strings.TrimSpace(s):
		return "The name must not start or end with a space."
	case strings.ContainsAny(s, newNameForbidden):
		return "The name must not contain * ? [ ] ` \\ / : \" < > |."
	case strings.IndexFunc(s, unicode.IsControl) >= 0:
		return "The name must not contain control characters."
	}
	return ""
}

func isDrivePath(s string) bool {
	if len(s) < 3 {
		return false
	}
	letter := (s[0] >= 'A' && s[0] <= 'Z') || (s[0] >= 'a' && s[0] <= 'z')
	return letter && s[1] == ':' && s[2] == '\\'
}

// CheckPath refuses a path that is not a local drive path or holds a character a cmdlet could take for a pattern. The
// script's Test-HostPath then checks the volume, the system folders, short names and links on the computer.
func CheckPath(s string) string {
	switch {
	case !isDrivePath(s):
		return "Use an absolute path on a local drive, such as C:\\Folder."
	case strings.ContainsAny(s, pathForbidden) || strings.Contains(s[2:], ":"):
		return "The path must not contain * ? [ ] ` / : < > \" |."
	case strings.IndexFunc(s, unicode.IsControl) >= 0:
		return "The path must not contain control characters."
	case shortName.MatchString(s):
		return "The path must not use a short (8.3) name."
	}
	for _, seg := range strings.Split(s[3:], "\\") {
		if seg == "." || seg == ".." {
			return "The path must not contain . or .. parts."
		}
	}
	return ""
}

// ---- results more than one package reads ----

// VMRow is one VM of a list (ADR-0099 section 10). Every state is the name of an enum in snake case.
type VMRow struct {
	ID                string   `json:"id"`
	Name              string   `json:"name"`
	State             string   `json:"state"`
	Generation        int      `json:"generation"`
	Version           string   `json:"version"`
	CPUCount          int      `json:"cpuCount"`
	CPUUsage          int      `json:"cpuUsage"`
	MemoryAssigned    int64    `json:"memoryAssigned"`
	MemoryDemand      int64    `json:"memoryDemand"`
	MemoryStartup     int64    `json:"memoryStartup"`
	DynamicMemory     bool     `json:"dynamicMemory"`
	UptimeSeconds     int64    `json:"uptimeSeconds"`
	Heartbeat         string   `json:"heartbeat"`
	ReplicationHealth string   `json:"replicationHealth"`
	Clustered         bool     `json:"clustered"`
	Incomplete        bool     `json:"incomplete"`
	Busy              bool     `json:"busy"`
	BIOSSerial        string   `json:"biosSerial"`
	MACs              []string `json:"macs"`
}

// InventoryVM is one VM of the inventory snapshot.
type InventoryVM struct {
	ID        string   `json:"id"`
	Name      string   `json:"name"`
	State     string   `json:"state"`
	Clustered bool     `json:"clustered"`
	Serial    string   `json:"serial"`
	GUID      string   `json:"guid"`
	MACs      []string `json:"macs"`
}

// Inventory is the hourly read of every VM, cut at a size, that the cluster guard and the alerts use.
type Inventory struct {
	Total     int           `json:"total"`
	Truncated bool          `json:"truncated"`
	VMs       []InventoryVM `json:"vms"`
}

// Changed is the result of a change: done, or a VMMS job to follow in Tasks, the row after it, and the values before and
// after as compact JSON text (the audit copies only text and numbers).
type Changed struct {
	Done  bool    `json:"done"`
	JobID string  `json:"jobId,omitempty"`
	Row   *VMRow  `json:"row,omitempty"`
	Old   *string `json:"old,omitempty"`
	New   *string `json:"new,omitempty"`
}

// GuardNotClustered refuses a change to a clustered VM before a job exists (409 clustered_vm), from the inventory the server
// last read. A missing or old inventory, a VM it does not list (a truncated list) or a request without a VM is not a refusal:
// the script checks again on the computer.
func GuardNotClustered(look winmod.SnapshotLookup, params map[string]any) error {
	id, _ := params["vmId"].(string)
	if id == "" || look == nil {
		return nil
	}
	raw, ok := look("hyperv.inventory", InventoryMaxAge)
	if !ok {
		return nil
	}
	var inv Inventory
	if err := json.Unmarshal(raw, &inv); err != nil {
		return nil //nolint:nilerr // an unreadable snapshot is not a refusal: the script checks again on the computer
	}
	for _, vm := range inv.VMs {
		if strings.EqualFold(vm.ID, id) && vm.Clustered {
			return apperr.Conflict("clustered_vm", "This virtual machine is clustered. Manage it in Failover Cluster Manager.")
		}
	}
	return nil
}

// ReserveOn is the Reserve entry of an operation that will write bytes to path: the volume is the path's lower-case drive letter
// (contract section 4; mount points are refused, so a letter names a volume). It is empty for a size that is not positive and for a
// path that CheckPath refuses, which the request is refused for anyway.
func ReserveOn(path string, bytes int64) []winmod.Reservation {
	if bytes <= 0 || CheckPath(path) != "" {
		return nil
	}
	return []winmod.Reservation{{VolumeID: strings.ToLower(path[:1]), Bytes: bytes}}
}

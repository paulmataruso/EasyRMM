package hardware

import (
	"runtime/debug"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// What is read besides disks (ADR-0065, slices 2 to 5, and software RAID of
// slice 8): SMBIOS memory modules and the motherboard, batteries, memory
// error counters and Windows hardware error events, temperatures, fans and
// throttle counters. Each section says how it was read, so that a virtual
// machine, a container and a missing driver each say what they are and never
// "healthy". Nothing is judged here.

// readExtras fills the report's sections beyond disks. A panic in a parser
// leaves the sections it had not yet made nil, which the server shows as
// not reported, and is logged.
func (r *Reader) readExtras(virtualization string, rep *agentproto.HardwareReport) {
	p := r.platform()
	if p.extras == nil {
		return
	}
	defer func() {
		if v := recover(); v != nil && r.Log != nil {
			r.Log.Error("hardware: reading memory, batteries and sensors failed", "panic", v, "stack", string(debug.Stack()))
		}
	}()
	p.extras(r.Inventory.Root, virtualization, rep)
}

// notHere is a section that cannot be read where the agent runs, for the
// reason the machine gives: a container's agent cannot reach the host's
// hardware (unavailable); a virtual machine has none of its own
// (unsupported).
func notHere(virtualization string) (agentproto.Section, bool) {
	switch {
	case virtualization == "container":
		return agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonContainer}, true
	case virtualMachine(virtualization):
		return agentproto.Section{State: agentproto.FactUnsupported, Reason: agentproto.ReasonVirtualMachine,
			Detail: "A virtual machine has no hardware of its own to read: " + virtualization + "."}, true
	}
	return agentproto.Section{}, false
}

// setSMBIOS fills the memory and board sections from an SMBIOS table, or
// from why there is none.
func setSMBIOS(rep *agentproto.HardwareReport, virtualization string, table []byte, err error) {
	if virtualization == "container" {
		sec := agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonContainer}
		rep.Memory = &agentproto.MemoryInfo{Section: sec}
		rep.Board = &agentproto.BoardInfo{Section: sec}
		return
	}
	mem, board := parseSMBIOS(table)
	if err != nil || mem == nil {
		sec := agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNoSMBIOS}
		if err != nil {
			sec.Detail = shortError(err)
		}
		rep.Memory = &agentproto.MemoryInfo{Section: sec}
		rep.Board = &agentproto.BoardInfo{Section: sec}
		return
	}
	if virtualMachine(virtualization) {
		// The modules are what the hypervisor tells the guest, not parts.
		mem.Detail = "Described by the hypervisor (" + virtualization + "), not real modules."
	}
	rep.Memory = mem
	if board == nil {
		// The table is there and has no baseboard record, as a hypervisor's
		// often has none: the firmware keeps no such fact.
		board = &agentproto.BoardInfo{Section: agentproto.Section{State: agentproto.FactUnsupported, Reason: agentproto.ReasonNotKept}}
	}
	rep.Board = board
}

func shortError(err error) string {
	s := err.Error()
	if len(s) > agentproto.MaxHardwareDetail {
		s = s[:agentproto.MaxHardwareDetail]
	}
	return s
}

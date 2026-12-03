package hardware

import (
	"encoding/binary"
	"errors"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// psuStruct is a type 39 structure with the offsets ADR-0065 reads.
func psuStruct(location, maker, model string, watts, characteristics uint16) []byte {
	f := make([]byte, 0x16-4)
	var strs []string
	str := func(off int, v string) {
		if v != "" {
			strs = append(strs, v)
			f[off-4] = byte(len(strs))
		}
	}
	str(5, location)
	str(7, maker)
	strs = append(strs, "SERIAL-1234") // the serial number, string 3 here: never read
	f[8-4] = byte(len(strs))
	str(0x0a, model)
	binary.LittleEndian.PutUint16(f[0x0c-4:], watts)
	binary.LittleEndian.PutUint16(f[0x0e-4:], characteristics)
	return smbios(39, f, strs...)
}

// chars makes type 39's characteristics: status (9:7), present (1),
// unplugged (2).
func chars(status int, present, unplugged bool) uint16 {
	c := uint16(status << 7)
	if present {
		c |= 1 << 1
	}
	if unplugged {
		c |= 1 << 2
	}
	return c
}

func TestParsePowerSupplies(t *testing.T) {
	table := append(psuStruct("PSU 1", "Delta", "DPS-750", 750, chars(3, true, false)),
		psuStruct("PSU 2", "Delta", "DPS-750", 750, chars(5, true, true))...)
	table = append(table, psuStruct("PSU 3", "", "", 0x8000, chars(3, false, false))...)
	table = append(table, psuStruct("", "", "", 0, chars(2, true, false))...)
	table = append(table, smbios(127, nil)...)
	got := parsePower(table)
	if len(got) != 4 {
		t.Fatalf("%d supplies: %+v", len(got), got)
	}
	if p := got[0]; p.Name != "PSU 1" || p.Manufacturer != "Delta" || p.Model != "DPS-750" || p.MaxWatts != 750 ||
		p.Status != agentproto.SupplyOK || p.Unplugged || p.Source != agentproto.SourceSMBIOS {
		t.Errorf("first: %+v", p)
	}
	if p := got[1]; p.Status != agentproto.SupplyCritical || !p.Unplugged {
		t.Errorf("second: %+v", p)
	}
	if p := got[2]; p.Status != agentproto.SupplyNotPresent || p.MaxWatts != 0 {
		t.Errorf("third: %+v", p)
	}
	if p := got[3]; p.Name != "Power supply 4" || p.Status != agentproto.SupplyUnknown {
		t.Errorf("fourth: %+v", p)
	}
	for _, p := range got {
		if p.Detail != "" || p.Model == "SERIAL-1234" || p.Name == "SERIAL-1234" || p.Manufacturer == "SERIAL-1234" {
			t.Errorf("a serial number leaked: %+v", p)
		}
	}
}

func TestParsePowerSuppliesAreCapped(t *testing.T) {
	var table []byte
	for range agentproto.MaxSupplies + 5 {
		table = append(table, psuStruct("PSU", "", "", 500, chars(3, true, false))...)
	}
	if n := len(parsePower(table)); n != agentproto.MaxSupplies {
		t.Errorf("%d supplies", n)
	}
	if got := parsePower(nil); got != nil {
		t.Errorf("%+v", got)
	}
}

func TestSetPowerStates(t *testing.T) {
	var rep agentproto.HardwareReport
	setPower(&rep, "container", nil, nil)
	if rep.Power.State != agentproto.FactUnavailable || rep.Power.Reason != agentproto.ReasonContainer {
		t.Errorf("container: %+v", rep.Power)
	}
	setPower(&rep, "kvm", psuStruct("PSU 1", "", "", 0, chars(3, true, false)), nil)
	if rep.Power.State != agentproto.FactUnsupported || rep.Power.Reason != agentproto.ReasonVirtualMachine || len(rep.Power.Supplies) != 0 {
		t.Errorf("virtual machine: %+v", rep.Power)
	}
	setPower(&rep, "", nil, errors.New("no table"))
	if rep.Power.State != agentproto.FactUnavailable || rep.Power.Reason != agentproto.ReasonNoSMBIOS {
		t.Errorf("no table: %+v", rep.Power)
	}
	setPower(&rep, "", smbios(127, nil), nil)
	if rep.Power.State != agentproto.FactUnsupported || rep.Power.Reason != agentproto.ReasonNotKept {
		t.Errorf("no supplies: %+v", rep.Power)
	}
	setPower(&rep, "", psuStruct("PSU 1", "", "", 0, chars(3, true, false)), nil)
	if rep.Power.State != agentproto.FactRead || len(rep.Power.Supplies) != 1 {
		t.Errorf("read: %+v", rep.Power)
	}
}

// hostInterface is a type 42 structure: a network host interface (0x40) with
// a 7-byte type-specific part and the given protocol records.
func hostInterface(records ...[]byte) []byte {
	f := []byte{hostInterfaceNetwork, 7, 0, 0, 0, 0, 0, 0, 0}
	f = append(f, byte(len(records)))
	for _, r := range records {
		f = append(f, r...)
	}
	return smbios(42, f)
}

func TestRedfishHostInterface(t *testing.T) {
	redfish := []byte{protocolRedfishOverIP, 3, 1, 2, 3}
	other := []byte{0x02, 2, 9, 9}
	if !hasRedfishHostInterface(hostInterface(other, redfish)) {
		t.Error("Redfish over IP after another record is not found")
	}
	if hasRedfishHostInterface(hostInterface(other)) {
		t.Error("another protocol is Redfish")
	}
	if hasRedfishHostInterface(smbios(42, []byte{0x04, 0})) || hasRedfishHostInterface(nil) {
		t.Error("a host interface of another type, or none, is Redfish")
	}
	// A record count that runs past the structure does not read past it.
	if hasRedfishHostInterface(smbios(42, []byte{hostInterfaceNetwork, 7, 0, 0, 0, 0, 0, 0, 0, 200})) {
		t.Error("a count past the end")
	}
}

func TestControllerFromSMBIOS(t *testing.T) {
	noIPMI := agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNoIPMI}
	c := controllerFromSMBIOS("", hostInterface([]byte{protocolRedfishOverIP, 0}), noIPMI)
	if c.State != agentproto.FactUnavailable || c.Reason != agentproto.ReasonNeedsCredentials || !c.RedfishHostInterface || c.Detail == "" {
		t.Errorf("with Redfish: %+v", c)
	}
	c = controllerFromSMBIOS("", nil, noIPMI)
	if c.Reason != agentproto.ReasonNoIPMI || c.RedfishHostInterface {
		t.Errorf("without: %+v", c)
	}
	c = controllerFromSMBIOS("vmware", nil, noIPMI)
	if c.State != agentproto.FactUnsupported || c.Reason != agentproto.ReasonVirtualMachine {
		t.Errorf("virtual machine: %+v", c)
	}
}

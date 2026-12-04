package hardware

import (
	"fmt"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Power supplies and the management controller's host interface, from
// SMBIOS (ADR-0065, slice 8): the same parser on Linux and Windows, and no
// driver. SMBIOS type 39 (System Power Supply) lists each supply with its
// location, maker, model, rated power and a status the firmware keeps; its
// status need not follow a failure while the computer runs, so the console
// says where it comes from. Type 42 (Management Controller Host Interface)
// tells whether the controller offers Redfish to the host, which needs
// credentials EasyRMM does not have.

const (
	smbiosPowerSupply     = 39
	smbiosHostInterface   = 42
	hostInterfaceNetwork  = 0x40 // "Network Host Interface"
	protocolRedfishOverIP = 0x04
)

// powerStatuses names the status bits (9:7) of type 39's characteristics.
var powerStatuses = map[int]string{
	3: agentproto.SupplyOK, 4: agentproto.SupplyNonCrit, 5: agentproto.SupplyCritical,
	1: agentproto.SupplyUnknown, 2: agentproto.SupplyUnknown,
}

// parsePower reads the power supplies of an SMBIOS table. Nil when the table
// lists none.
func parsePower(table []byte) []agentproto.PowerSupply {
	var out []agentproto.PowerSupply
	for _, s := range smbStructs(table) {
		if s.typ != smbiosPowerSupply || len(out) == agentproto.MaxSupplies {
			continue
		}
		chars := s.u16(0x0e)
		p := agentproto.PowerSupply{
			Name:         cleanSMB(s.str(5)),
			Source:       agentproto.SourceSMBIOS,
			Manufacturer: cleanSMB(s.str(7)),
			Model:        cleanSMB(s.str(0x0a)),
			Status:       powerStatuses[(chars>>7)&7],
			Unplugged:    chars&(1<<2) != 0,
		}
		// The serial number (string 8) and asset tag (9) are not read.
		// The rated power is in watts (dmidecode prints it as W; the DMTF text
		// says milliwatts, which a 16-bit field could not hold), 0x8000 unknown.
		if w := s.u16(0x0c); w != 0 && w != 0x8000 {
			p.MaxWatts = w
		}
		if p.Status == "" {
			p.Status = agentproto.SupplyUnknown
		}
		if chars&(1<<1) == 0 {
			p.Status, p.Unplugged = agentproto.SupplyNotPresent, false
		}
		if p.Name == "" {
			p.Name = fmt.Sprintf("Power supply %d", len(out)+1)
		}
		out = append(out, p)
	}
	return out
}

// hasRedfishHostInterface reports whether the table lists a Management
// Controller Host Interface with a Redfish over IP protocol record
// (DSP0270): the interface's type-specific data is data[6:6+n], then a
// count of protocol records, each type, length and data.
func hasRedfishHostInterface(table []byte) bool {
	for _, s := range smbStructs(table) {
		if s.typ != smbiosHostInterface || s.u8(4) != hostInterfaceNetwork {
			continue
		}
		off := 6 + s.u8(5)
		n := s.u8(off)
		off++
		for i := 0; i < n && off+2 <= len(s.data); i++ {
			if s.u8(off) == protocolRedfishOverIP {
				return true
			}
			off += 2 + s.u8(off+1)
		}
	}
	return false
}

// setPower fills the report's power section from the SMBIOS table; IPMI
// sensors are added by the caller where the platform has them.
func setPower(rep *agentproto.HardwareReport, virtualization string, table []byte, err error) {
	if sec, no := notHere(virtualization); no {
		rep.Power = &agentproto.PowerReport{Section: sec}
		return
	}
	if err != nil {
		rep.Power = &agentproto.PowerReport{Section: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNoSMBIOS, Detail: shortError(err)}}
		return
	}
	supplies := parsePower(table)
	if len(supplies) == 0 {
		rep.Power = &agentproto.PowerReport{Section: agentproto.Section{State: agentproto.FactUnsupported, Reason: agentproto.ReasonNotKept,
			Detail: "The firmware lists no power supplies."}}
		return
	}
	rep.Power = &agentproto.PowerReport{Section: agentproto.Section{State: agentproto.FactRead}, Supplies: supplies}
}

// controllerFromSMBIOS is the management controller's section when nothing
// else could be read: unavailable, with the Redfish host interface noted.
func controllerFromSMBIOS(virtualization string, table []byte, ipmi agentproto.Section) *agentproto.ControllerReport {
	if sec, no := notHere(virtualization); no {
		return &agentproto.ControllerReport{Section: sec}
	}
	c := &agentproto.ControllerReport{Section: ipmi, RedfishHostInterface: hasRedfishHostInterface(table)}
	if c.State != agentproto.FactRead && c.RedfishHostInterface {
		c.Detail = "The controller offers Redfish to this computer, which needs credentials EasyRMM does not have."
		if c.Reason == agentproto.ReasonNoIPMI {
			c.Reason = agentproto.ReasonNeedsCredentials
		}
	}
	return c
}

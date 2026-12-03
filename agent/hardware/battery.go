package hardware

import (
	"encoding/binary"
	"errors"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Windows' battery structures (batclass.h), parsed in plain Go on every
// platform so they are tested everywhere. The IOCTLs that fill them are in
// battery_windows.go.

// Sizes of the structures: BATTERY_INFORMATION is 36 bytes, BATTERY_STATUS 16.
const (
	batteryInformationSize = 36
	batteryStatusSize      = 16
)

// Capabilities bits of BATTERY_INFORMATION.
const (
	// batterySystem: the battery is a system battery (not a UPS's or a
	// peripheral's).
	batterySystem = 0x80000000
	// batteryCapacityRelative: capacities are not in mWh but in a relative
	// unit, so no wear can be made from them.
	batteryCapacityRelative = 0x40000000
)

// PowerState bits of BATTERY_STATUS.
const (
	batteryOnLine      = 0x1
	batteryDischarging = 0x2
	batteryCharging    = 0x4
)

// batteryUnknownCapacity is what BATTERY_STATUS holds when the charge is not
// known.
const batteryUnknownCapacity = 0xffffffff

var errShortBattery = errors.New("the battery's answer is too short")

// batteryInformation is BATTERY_INFORMATION: Capabilities, Technology,
// Chemistry (4 ASCII bytes), DesignedCapacity, FullChargedCapacity and
// CycleCount.
type batteryInformation struct {
	capabilities uint32
	chemistry    string
	designed     uint32
	full         uint32
	cycles       uint32
}

func parseBatteryInformation(b []byte) (batteryInformation, error) {
	if len(b) < batteryInformationSize {
		return batteryInformation{}, errShortBattery
	}
	return batteryInformation{
		capabilities: binary.LittleEndian.Uint32(b[0:]),
		chemistry:    strings.TrimSpace(strings.Trim(string(b[8:12]), "\x00")),
		designed:     binary.LittleEndian.Uint32(b[12:]),
		full:         binary.LittleEndian.Uint32(b[16:]),
		cycles:       binary.LittleEndian.Uint32(b[32:]),
	}, nil
}

// batteryStatusInfo is BATTERY_STATUS: PowerState and the present capacity.
type batteryStatusInfo struct {
	powerState uint32
	capacity   uint32
}

func parseBatteryStatus(b []byte) (batteryStatusInfo, error) {
	if len(b) < batteryStatusSize {
		return batteryStatusInfo{}, errShortBattery
	}
	return batteryStatusInfo{powerState: binary.LittleEndian.Uint32(b[0:]), capacity: binary.LittleEndian.Uint32(b[4:])}, nil
}

// windowsBattery makes the report's battery from what the IOCTLs returned.
// Capacities in a relative unit, or 0 or 0xFFFFFFFF, are not read; a cycle
// count of 0 means the battery does not count (the structure says so).
func windowsBattery(name string, info batteryInformation, st *batteryStatusInfo) agentproto.Battery {
	b := agentproto.Battery{Name: name, Chemistry: cleanSMB(info.chemistry), Status: agentproto.BatteryUnknown}
	relative := info.capabilities&batteryCapacityRelative != 0
	capacity := func(v uint32) agentproto.Fact {
		switch {
		case relative:
			return agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
		case v == 0 || v == batteryUnknownCapacity:
			return agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
		}
		return agentproto.Read(int64(v))
	}
	b.DesignCapacity, b.FullCapacity = capacity(info.designed), capacity(info.full)
	if !relative {
		b.Unit = agentproto.UnitMWh
	}
	if info.cycles == 0 {
		b.Cycles = agentproto.NotRead(agentproto.FactUnsupported, agentproto.ReasonNotKept)
	} else {
		b.Cycles = agentproto.Read(int64(info.cycles))
	}
	b.ChargePercent = agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
	if st != nil {
		switch {
		case st.powerState&batteryCharging != 0:
			b.Status = agentproto.BatteryCharging
		case st.powerState&batteryDischarging != 0:
			b.Status = agentproto.BatteryDischarging
		case st.powerState&batteryOnLine != 0:
			b.Status = agentproto.BatteryIdle
		}
		if !relative && info.full != 0 && info.full != batteryUnknownCapacity && st.capacity != batteryUnknownCapacity {
			b.ChargePercent = agentproto.Read(min(int64(st.capacity)*100/int64(info.full), 100))
		}
	}
	return b
}

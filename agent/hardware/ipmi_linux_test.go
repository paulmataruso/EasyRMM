//go:build linux

package hardware

import (
	"errors"
	"os"
	"testing"
	"unsafe"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestIPMIIoctlNumbers(t *testing.T) {
	if unsafe.Sizeof(uintptr(0)) != 8 {
		t.Skip("the known numbers are the 64-bit ones")
	}
	// linux/ipmi.h on a 64-bit kernel: IPMICTL_SEND_COMMAND and
	// IPMICTL_RECEIVE_MSG_TRUNC.
	if ipmiSendCommand != 0x8028690d || ipmiReceiveTrnc != 0xc030690b {
		t.Errorf("%#x %#x", ipmiSendCommand, ipmiReceiveTrnc)
	}
}

func withIPMI(t *testing.T, open func() (ipmiConn, error)) {
	t.Helper()
	old := ipmiOpen
	ipmiOpen = open
	t.Cleanup(func() { ipmiOpen = old })
}

func TestReadControllerFillsSensorsAndPower(t *testing.T) {
	withIPMI(t, func() (ipmiConn, error) { return newBMC(), nil })
	rep := agentproto.HardwareReport{
		Sensors: &agentproto.SensorReport{Section: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNoSensors}},
		Power:   &agentproto.PowerReport{Section: agentproto.Section{State: agentproto.FactUnsupported, Reason: agentproto.ReasonNotKept}},
	}
	table := hostInterface([]byte{protocolRedfishOverIP, 0})
	readController("/", table, &rep)
	if c := rep.Controller; c == nil || c.State != agentproto.FactRead || !c.IPMI || c.Vendor != "Dell" || !c.RedfishHostInterface {
		t.Fatalf("controller %+v", c)
	}
	if rep.Sensors.State != agentproto.FactRead || len(rep.Sensors.Sensors) != 3 {
		t.Errorf("sensors %+v", rep.Sensors)
	}
	if rep.Power.State != agentproto.FactRead || len(rep.Power.Supplies) != 3 {
		t.Errorf("power %+v", rep.Power)
	}
}

func TestReadControllerWithoutADevice(t *testing.T) {
	withIPMI(t, func() (ipmiConn, error) { return nil, os.ErrNotExist })
	var rep agentproto.HardwareReport
	readController("/", nil, &rep)
	if c := rep.Controller; c.State != agentproto.FactUnavailable || c.Reason != agentproto.ReasonNoIPMI || c.IPMI {
		t.Errorf("no device: %+v", c)
	}
	// A Redfish host interface changes the reason, not the state.
	rep = agentproto.HardwareReport{}
	readController("/", hostInterface([]byte{protocolRedfishOverIP, 0}), &rep)
	if c := rep.Controller; c.Reason != agentproto.ReasonNeedsCredentials || !c.RedfishHostInterface {
		t.Errorf("redfish: %+v", c)
	}
	// A device that cannot be opened for want of rights says so.
	withIPMI(t, func() (ipmiConn, error) { return nil, os.ErrPermission })
	rep = agentproto.HardwareReport{}
	readController("/", nil, &rep)
	if c := rep.Controller; c.Reason != agentproto.ReasonAccessDenied {
		t.Errorf("permission: %+v", c)
	}
	// The device is never opened under a test's root.
	opened := false
	withIPMI(t, func() (ipmiConn, error) { opened = true; return nil, errors.New("no") })
	readController(t.TempDir(), nil, &rep)
	if opened || rep.Controller.Reason != agentproto.ReasonNoIPMI {
		t.Errorf("opened %v: %+v", opened, rep.Controller)
	}
}

func TestReadControllerThatDoesNotAnswer(t *testing.T) {
	bmc := newBMC()
	bmc.deviceID = nil
	withIPMI(t, func() (ipmiConn, error) { return bmc, nil })
	var rep agentproto.HardwareReport
	readController("/", nil, &rep)
	if c := rep.Controller; c.State != agentproto.FactUnknown || c.Reason != agentproto.ReasonIOError {
		t.Errorf("%+v", c)
	}
	bmc = newBMC()
	bmc.failSDR = true
	rep = agentproto.HardwareReport{Sensors: &agentproto.SensorReport{Section: agentproto.Section{State: agentproto.FactRead}}}
	readController("/", nil, &rep)
	if c := rep.Controller; c.State != agentproto.FactRead || c.Detail == "" || len(rep.Sensors.Sensors) != 0 {
		t.Errorf("repository failed: %+v", c)
	}
}

func TestMergeCaps(t *testing.T) {
	s := &agentproto.SensorReport{Section: agentproto.Section{State: agentproto.FactRead}}
	more := make([]agentproto.Sensor, agentproto.MaxSensors+10)
	if got := mergeSensors(s, more); len(got.Sensors) != agentproto.MaxSensors {
		t.Errorf("%d sensors", len(got.Sensors))
	}
	p := &agentproto.PowerReport{Section: agentproto.Section{State: agentproto.FactRead}}
	if got := mergeSupplies(p, make([]agentproto.PowerSupply, agentproto.MaxSupplies+3)); len(got.Supplies) != agentproto.MaxSupplies {
		t.Errorf("%d supplies", len(got.Supplies))
	}
	if got := mergeSensors(s, nil); got != s {
		t.Error("nothing to add changed the report")
	}
}

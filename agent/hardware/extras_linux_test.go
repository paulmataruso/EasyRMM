//go:build linux

package hardware

import (
	"context"
	"testing"

	"github.com/paulmataruso/easyrmm/agent/inventory"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestExtrasLinuxStates(t *testing.T) {
	// A virtual machine: batteries, error counters and sensors are
	// unsupported with the reason, never healthy.
	var rep agentproto.HardwareReport
	extrasLinux(t.TempDir(), "kvm", &rep)
	if rep.Batteries.State != agentproto.FactUnsupported || rep.Batteries.Reason != agentproto.ReasonVirtualMachine ||
		rep.Errors.Memory.State != agentproto.FactUnsupported || rep.Sensors.State != agentproto.FactUnsupported {
		t.Errorf("vm: %+v %+v %+v", rep.Batteries, rep.Errors, rep.Sensors)
	}
	// A container: unavailable.
	rep = agentproto.HardwareReport{}
	extrasLinux(t.TempDir(), "container", &rep)
	if rep.Batteries.State != agentproto.FactUnavailable || rep.Sensors.Reason != agentproto.ReasonContainer || rep.RAID != nil {
		t.Errorf("container: %+v", rep)
	}
	// Physical, with nothing exposed: each says what it could not read.
	rep = agentproto.HardwareReport{}
	extrasLinux(t.TempDir(), "", &rep)
	if rep.Batteries.Reason != agentproto.ReasonNoBattery || rep.Errors.Memory.Reason != agentproto.ReasonNoEDAC ||
		rep.Sensors.Reason != agentproto.ReasonNoSensors || rep.Memory.Reason != agentproto.ReasonNoSMBIOS {
		t.Errorf("physical: %+v %+v %+v %+v", rep.Batteries, rep.Errors, rep.Sensors, rep.Memory)
	}
}

func TestReaderFillsExtras(t *testing.T) {
	called := ""
	r := &Reader{
		Inventory: inventory.Collector{Root: "/root"},
		sys: &platform{
			plan: func(string, inventory.ListedDisk) (*failure, target) { return nil, target{} },
			extras: func(root, virt string, rep *agentproto.HardwareReport) {
				called = root
				rep.Batteries = &agentproto.BatteryReport{Section: agentproto.Section{State: agentproto.FactUnsupported, Reason: agentproto.ReasonNoBattery}}
			},
		},
	}
	rep := r.Read(context.Background())
	if called != "/root" || rep.Batteries == nil || rep.Batteries.Reason != agentproto.ReasonNoBattery {
		t.Errorf("%q %+v", called, rep.Batteries)
	}
	// A panic in a reader leaves the sections nil and does not end the
	// agent.
	r.sys.extras = func(string, string, *agentproto.HardwareReport) { panic("boom") }
	if rep := r.Read(context.Background()); rep.Batteries != nil {
		t.Errorf("%+v", rep.Batteries)
	}
}

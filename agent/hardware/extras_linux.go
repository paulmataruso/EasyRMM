//go:build linux

package hardware

import (
	"os"
	"path/filepath"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// ipmiOpen opens the kernel's IPMI device; a variable so that tests can give
// a controller.
var ipmiOpen = openIPMI

// ipmiWalk bounds the walk of the controller's sensor repository.
const ipmiWalk = 20 * time.Second

// extrasLinux reads the sections beyond disks from sysfs, procfs and the
// firmware's SMBIOS table, all of which the agent, running as root, can
// read, and from the kernel's IPMI device where there is one.
func extrasLinux(root, virtualization string, rep *agentproto.HardwareReport) {
	table, err := os.ReadFile(filepath.Join(root, "/sys/firmware/dmi/tables/DMI")) //nolint:gosec // firmware table, under the collector's root
	setSMBIOS(rep, virtualization, table, err)
	setPower(rep, virtualization, table, err)

	if sec, no := notHere(virtualization); no {
		rep.Batteries = &agentproto.BatteryReport{Section: sec}
		rep.Errors = &agentproto.ErrorReport{Memory: sec}
		rep.Sensors = &agentproto.SensorReport{Section: sec}
		rep.Controller = &agentproto.ControllerReport{Section: sec}
	} else {
		rep.Batteries = readPowerSupply(root)
		mem, counters := readEDAC(root)
		rep.Errors = &agentproto.ErrorReport{Memory: mem, Counters: counters}
		rep.Sensors = readSensors(root)
		readController(root, table, rep)
	}
	// Software RAID works in a virtual machine as anywhere; a container
	// shares the host's /proc/mdstat, which is not its own.
	if virtualization != "container" {
		rep.RAID = readMDStat(root)
	}
}

// readController talks to the management controller through the kernel's
// IPMI device, only on the machine itself (not under a test's root), and
// adds what it gives to the sensors and the power supplies.
func readController(root string, table []byte, rep *agentproto.HardwareReport) {
	noIPMI := agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNoIPMI,
		Detail: "No IPMI device: the ipmi_devintf driver is not loaded or the computer has no management controller."}
	if root != "" && root != "/" {
		rep.Controller = controllerFromSMBIOS("", table, noIPMI)
		return
	}
	conn, err := ipmiOpen()
	if err != nil {
		sec := noIPMI
		if !os.IsNotExist(err) {
			sec.Reason, sec.Detail = agentproto.ReasonAccessDenied, shortError(err)
		}
		rep.Controller = controllerFromSMBIOS("", table, sec)
		return
	}
	defer conn.close()
	res, err := readIPMI(conn, time.Now().Add(ipmiWalk))
	if res.controller == nil {
		rep.Controller = controllerFromSMBIOS("", table, agentproto.Section{State: agentproto.FactUnknown, Reason: agentproto.ReasonIOError, Detail: shortError(err)})
		return
	}
	res.controller.RedfishHostInterface = hasRedfishHostInterface(table)
	if err != nil {
		res.controller.Detail = "The controller answered, its sensors could not all be read: " + shortError(err)
	}
	rep.Controller = res.controller
	if rep.Sensors != nil {
		rep.Sensors = mergeSensors(rep.Sensors, res.sensors)
	}
	if rep.Power != nil {
		rep.Power = mergeSupplies(rep.Power, res.supplies)
	}
}

// mergeSensors adds the controller's sensors to the system's. A report that
// had none (State not read) becomes one that was read when the controller
// gave some.
func mergeSensors(s *agentproto.SensorReport, more []agentproto.Sensor) *agentproto.SensorReport {
	if len(more) == 0 {
		return s
	}
	if s.State != agentproto.FactRead {
		s = &agentproto.SensorReport{Section: agentproto.Section{State: agentproto.FactRead}}
	}
	for _, m := range more {
		if len(s.Sensors) < agentproto.MaxSensors {
			s.Sensors = append(s.Sensors, m)
		}
	}
	return s
}

// mergeSupplies adds the controller's power supply sensors to the firmware's
// list. Where the controller gave any, they are the live ones and the
// firmware's static list stays beside them.
func mergeSupplies(p *agentproto.PowerReport, more []agentproto.PowerSupply) *agentproto.PowerReport {
	if len(more) == 0 {
		return p
	}
	if p.State != agentproto.FactRead {
		p = &agentproto.PowerReport{Section: agentproto.Section{State: agentproto.FactRead}}
	}
	for _, m := range more {
		if len(p.Supplies) < agentproto.MaxSupplies {
			p.Supplies = append(p.Supplies, m)
		}
	}
	return p
}

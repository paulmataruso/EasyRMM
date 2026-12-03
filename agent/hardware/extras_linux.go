//go:build linux

package hardware

import (
	"os"
	"path/filepath"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// extrasLinux reads the sections beyond disks from sysfs, procfs and the
// firmware's SMBIOS table, all of which the agent, running as root, can
// read.
func extrasLinux(root, virtualization string, rep *agentproto.HardwareReport) {
	table, err := os.ReadFile(filepath.Join(root, "/sys/firmware/dmi/tables/DMI")) //nolint:gosec // firmware table, under the collector's root
	setSMBIOS(rep, virtualization, table, err)

	if sec, no := notHere(virtualization); no {
		rep.Batteries = &agentproto.BatteryReport{Section: sec}
		rep.Errors = &agentproto.ErrorReport{Memory: sec}
		rep.Sensors = &agentproto.SensorReport{Section: sec}
	} else {
		rep.Batteries = readPowerSupply(root)
		mem, counters := readEDAC(root)
		rep.Errors = &agentproto.ErrorReport{Memory: mem, Counters: counters}
		rep.Sensors = readSensors(root)
	}
	// Software RAID works in a virtual machine as anywhere; a container
	// shares the host's /proc/mdstat, which is not its own.
	if virtualization != "container" {
		rep.RAID = readMDStat(root)
	}
}

package hardware

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// smartctl on Linux and Windows, where an operator installed it (ADR-0065, slice 8).
// EasyRMM never installs it. It is asked only for the disks EasyRMM's own
// readers cannot read: behind a USB bridge or a SCSI/SAS/SATA host adapter
// that does not pass ATA commands, never for one that was read, and the
// answer is held to the same facts and the same judging as any other (route
// "smartctl"). The command is fixed: read-only (-i -H -A), JSON, never
// waking a disk that sleeps (-n standby), and the device is the inventory's
// disk name, checked to be a plain name.

// smartctlRoute is DiskHealth.Route for a reading made through smartctl.
const smartctlRoute = "smartctl"

// smartctlWait bounds one smartctl run.
const smartctlWait = 20 * time.Second

// smartctlReasons are the reasons of a disk not read that smartctl is asked
// about: the disk is reachable, EasyRMM's own commands do not reach it.
var smartctlReasons = map[string]bool{
	agentproto.ReasonUSBBridge: true, agentproto.ReasonProtocolNotRead: true, agentproto.ReasonStorageDriver: true,
	agentproto.ReasonDeviceRefused: true,
}

// smartctlRunner runs smartctl for a device and returns its standard output
// (JSON) and exit status. nil is the real command.
type smartctlRunner func(ctx context.Context, device string) (out []byte, exit int, err error)

// findSmartctl returns the path of an installed smartctl, "" when none.
// PATH of a service is short, so the usual places are tried too.
func findSmartctl() string {
	if p, err := exec.LookPath("smartctl"); err == nil {
		return p
	}
	for _, p := range []string{`C:\Program Files\smartmontools\bin\smartctl.exe`, `C:\Program Files (x86)\smartmontools\bin\smartctl.exe`, "/usr/sbin/smartctl", "/usr/local/sbin/smartctl", "/sbin/smartctl", "/usr/bin/smartctl", "/usr/local/bin/smartctl"} {
		if m, err := filepath.Glob(p); err == nil && len(m) == 1 {
			return p
		}
	}
	return ""
}

// runSmartctl is the real runner.
func runSmartctl(path string) smartctlRunner {
	return func(ctx context.Context, device string) ([]byte, int, error) {
		ctx, cancel := context.WithTimeout(ctx, smartctlWait)
		defer cancel()
		// device is /dev/ and a plain name (see plainDiskName), so it cannot
		// be taken for an option.
		cmd := exec.CommandContext(ctx, path, "--json=c", "-n", "standby", "-i", "-H", "-A", "-l", "selftest", device) //nolint:gosec // fixed arguments, checked device name
		var out bytes.Buffer
		cmd.Stdout = &out
		err := cmd.Run()
		var ee *exec.ExitError
		if errors.As(err, &ee) {
			// smartctl's exit status is a bit mask; the JSON is still there.
			return out.Bytes(), ee.ExitCode(), nil
		}
		return out.Bytes(), 0, err
	}
}

// smartctlDevice is the device name smartctl is given for a disk: /dev/ and
// the kernel's name on Linux; on Windows /dev/pdN for PhysicalDriveN, which
// is how smartctl names it. "" for a name that is neither.
func smartctlDevice(goos, name string) string {
	if goos == "windows" {
		n, ok := strings.CutPrefix(name, "PhysicalDrive")
		if !ok || n == "" || len(n) > 3 {
			return ""
		}
		for _, c := range n {
			if c < '0' || c > '9' {
				return ""
			}
		}
		return "/dev/pd" + n
	}
	if !plainDiskName(name) {
		return ""
	}
	return "/dev/" + name
}

// plainDiskName reports whether name is a kernel disk name: letters and
// digits only.
func plainDiskName(name string) bool {
	if name == "" || len(name) > 32 {
		return false
	}
	for _, c := range name {
		if (c < 'a' || c > 'z') && (c < '0' || c > '9') {
			return false
		}
	}
	return true
}

// useSmartctl asks smartctl about the disks the readers could not read.
func (r *Reader) useSmartctl(ctx context.Context, report *agentproto.HardwareReport) {
	run := r.smartctl
	if run == nil {
		if runtime.GOOS != "linux" && runtime.GOOS != "windows" {
			return
		}
		path := findSmartctl()
		if path == "" {
			return
		}
		run = runSmartctl(path)
	}
	for i := range report.Disks {
		d := &report.Disks[i]
		dev := smartctlDevice(runtime.GOOS, d.Name)
		if d.State == agentproto.FactRead || !smartctlReasons[d.Reason] || dev == "" || ctx.Err() != nil {
			continue
		}
		out, exit, err := run(ctx, dev)
		var h agentproto.DiskHealth
		perr := err
		if err == nil {
			h, perr = parseSmartctl(out, exit)
		}
		if perr != nil {
			// What EasyRMM's own reader said stays; smartctl's failure is said
			// in the detail.
			d.Detail = clip(d.Detail + " smartctl: " + perr.Error())
			continue
		}
		h.Name, h.Model, h.Serial, h.ReadAt = d.Name, d.Model, d.Serial, r.clock()
		*d = h
	}
}

// smartctlJSON is the part of smartctl's JSON output that is read.
type smartctlJSON struct {
	Smartctl struct {
		ExitStatus int `json:"exit_status"`
	} `json:"smartctl"`
	Device struct {
		Protocol string `json:"protocol"`
	} `json:"device"`
	SmartStatus *struct {
		Passed bool `json:"passed"`
	} `json:"smart_status"`
	Temperature *struct {
		Current *int64 `json:"current"`
	} `json:"temperature"`
	PowerOnTime *struct {
		Hours *int64 `json:"hours"`
	} `json:"power_on_time"`
	ATA *struct {
		Table []struct {
			ID     uint8 `json:"id"`
			Value  uint8 `json:"value"`
			Worst  uint8 `json:"worst"`
			Thresh uint8 `json:"thresh"`
			Flags  struct {
				Value uint16 `json:"value"`
			} `json:"flags"`
			Raw struct {
				Value uint64 `json:"value"`
			} `json:"raw"`
		} `json:"table"`
	} `json:"ata_smart_attributes"`
	ATASelfTest *struct {
		Standard struct {
			Table []struct {
				Status struct {
					Value uint8 `json:"value"`
				} `json:"status"`
				Hours *int64 `json:"lifetime_hours"`
			} `json:"table"`
		} `json:"standard"`
	} `json:"ata_smart_self_test_log"`
	NVMeSelfTest *struct {
		Table []struct {
			Result struct {
				Value uint8 `json:"value"`
			} `json:"self_test_result"`
			Hours *int64 `json:"power_on_hours"`
		} `json:"table"`
	} `json:"nvme_self_test_log"`
	NVMe *struct {
		CriticalWarning *int64 `json:"critical_warning"`
		Temperature     *int64 `json:"temperature"`
		AvailableSpare  *int64 `json:"available_spare"`
		SpareThreshold  *int64 `json:"available_spare_threshold"`
		PercentageUsed  *int64 `json:"percentage_used"`
		MediaErrors     *int64 `json:"media_errors"`
		ErrorLogEntries *int64 `json:"num_err_log_entries"`
		PowerOnHours    *int64 `json:"power_on_hours"`
		UnsafeShutdowns *int64 `json:"unsafe_shutdowns"`
		DataUnitsWrite  *int64 `json:"data_units_written"`
	} `json:"nvme_smart_health_information_log"`
}

// fact is a read fact from a number smartctl may have left out.
func optFact(v *int64) agentproto.Fact {
	if v == nil || *v < 0 {
		return agentproto.Fact{}
	}
	return agentproto.Read(*v)
}

// parseSmartctl turns smartctl's JSON into a disk reading. Exit status bits 0
// (command line) and 1 (device open failed) mean there is no reading;
// bits 2 and up say what SMART found and are the drive's, not smartctl's,
// failure. Only ATA and NVMe readings are taken: SCSI's health is a later
// slice.
func parseSmartctl(out []byte, exit int) (agentproto.DiskHealth, error) {
	var j smartctlJSON
	if err := json.Unmarshal(out, &j); err != nil {
		return agentproto.DiskHealth{}, errors.New("no JSON answer")
	}
	if exit&3 != 0 || j.Smartctl.ExitStatus&3 != 0 {
		return agentproto.DiskHealth{}, fmt.Errorf("it could not read the device (exit status %d)", exit)
	}
	h := agentproto.DiskHealth{State: agentproto.FactRead, Route: smartctlRoute}
	switch {
	case j.NVMe != nil:
		n := j.NVMe
		h.Protocol = agentproto.ProtocolNVMe
		h.CriticalWarning = optFact(n.CriticalWarning)
		h.Temperature = optFact(firstNum(n.Temperature, tempOf(j)))
		h.Wear, h.AvailableSpare, h.AvailableSpareThreshold = optFact(n.PercentageUsed), optFact(n.AvailableSpare), optFact(n.SpareThreshold)
		h.MediaErrors, h.DriveErrors = optFact(n.MediaErrors), optFact(n.ErrorLogEntries)
		h.PowerOnHours, h.UnsafeShutdowns, h.DataWritten = optFact(n.PowerOnHours), optFact(n.UnsafeShutdowns), optFact(n.DataUnitsWrite)
		if h.CriticalWarning.State == "" {
			return agentproto.DiskHealth{}, errors.New("no critical warning in its answer")
		}
		var entries []agentproto.SelfTestEntry
		if j.NVMeSelfTest != nil {
			for _, e := range j.NVMeSelfTest.Table {
				entries = append(entries, agentproto.SelfTestEntry{Outcome: nvmeOutcome(e.Result.Value), Hours: hoursOr(e.Hours)})
			}
		}
		h.SelfTest, h.SelfTestHours = selfTestFacts(entries, nil)
	case j.ATA != nil && len(j.ATA.Table) > 0:
		h.Protocol = agentproto.ProtocolATA
		if j.SmartStatus != nil {
			st := int64(agentproto.SMARTPassed)
			if !j.SmartStatus.Passed {
				st = agentproto.SMARTThresholdExceeded
			}
			h.SMARTStatus = agentproto.Read(st)
		}
		h.Thresholds = agentproto.Fact{State: agentproto.FactRead}
		h.Temperature = optFact(tempOf(j))
		if j.PowerOnTime != nil {
			h.PowerOnHours = optFact(j.PowerOnTime.Hours)
		}
		for _, a := range j.ATA.Table {
			if len(h.Attributes) == agentproto.MaxAttributes {
				break
			}
			t := a.Thresh
			h.Attributes = append(h.Attributes, agentproto.Attribute{ID: a.ID, Flags: a.Flags.Value, Value: a.Value, Worst: a.Worst, Threshold: &t, Raw: a.Raw.Value & (1<<48 - 1)})
			raw := int64(a.Raw.Value & 0xffffffff)
			switch a.ID {
			case 5:
				h.ReallocatedSectors = agentproto.Read(raw)
			case 197:
				h.PendingSectors = agentproto.Read(raw)
			case 198:
				h.UncorrectableSectors = agentproto.Read(raw)
			}
		}
		var entries []agentproto.SelfTestEntry
		if j.ATASelfTest != nil {
			// The status byte's high nibble is the execution status; smartctl
			// lists the latest test first.
			for _, e := range j.ATASelfTest.Standard.Table {
				entries = append(entries, agentproto.SelfTestEntry{Outcome: ataOutcome(e.Status.Value >> 4), Hours: hoursOr(e.Hours)})
			}
		}
		h.SelfTest, h.SelfTestHours = selfTestFacts(entries, nil)
	default:
		return agentproto.DiskHealth{}, errors.New("it gave no ATA or NVMe health data (its SCSI health is not read)")
	}
	return h, nil
}

func tempOf(j smartctlJSON) *int64 {
	if j.Temperature == nil {
		return nil
	}
	return j.Temperature.Current
}

func firstNum(a, b *int64) *int64 {
	if a != nil {
		return a
	}
	return b
}

// hoursOr is a log entry's power-on hours, -1 when smartctl left it out.
func hoursOr(v *int64) int64 {
	if v == nil {
		return -1
	}
	return *v
}

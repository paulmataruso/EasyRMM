package hardware

import (
	"context"
	"errors"
	"runtime"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// What smartctl 7.x prints with --json=c -i -H -A, shortened to the fields
// that are read.
const smartctlATA = `{"json_format_version":[1,0],"smartctl":{"version":[7,4],"exit_status":0},
"device":{"name":"/dev/sdb","info_name":"/dev/sdb [SAT]","type":"sat","protocol":"ATA"},
"model_name":"ST4000DM004-2CV104","smart_status":{"passed":true},
"ata_smart_attributes":{"revision":10,"table":[
 {"id":1,"name":"Raw_Read_Error_Rate","value":100,"worst":64,"thresh":6,"flags":{"value":15,"prefailure":true},"raw":{"value":0,"string":"0"}},
 {"id":5,"name":"Reallocated_Sector_Ct","value":98,"worst":98,"thresh":10,"flags":{"value":51,"prefailure":true},"raw":{"value":16,"string":"16"}},
 {"id":197,"name":"Current_Pending_Sector","value":100,"worst":100,"thresh":0,"flags":{"value":18},"raw":{"value":8,"string":"8"}},
 {"id":198,"name":"Offline_Uncorrectable","value":100,"worst":100,"thresh":0,"flags":{"value":16},"raw":{"value":0,"string":"0"}}]},
"power_on_time":{"hours":12345},"temperature":{"current":34}}`

const smartctlNVMe = `{"smartctl":{"exit_status":0},"device":{"name":"/dev/nvme0","type":"nvme","protocol":"NVMe"},
"smart_status":{"passed":true,"nvme":{"value":0}},
"nvme_smart_health_information_log":{"critical_warning":0,"temperature":41,"available_spare":100,"available_spare_threshold":10,
"percentage_used":3,"data_units_written":987654,"power_on_hours":4321,"unsafe_shutdowns":12,"media_errors":0,"num_err_log_entries":2},
"temperature":{"current":41}}`

func TestParseSmartctlATA(t *testing.T) {
	h, err := parseSmartctl([]byte(smartctlATA), 0)
	if err != nil {
		t.Fatal(err)
	}
	if h.State != agentproto.FactRead || h.Protocol != agentproto.ProtocolATA || h.Route != smartctlRoute {
		t.Fatalf("%+v", h)
	}
	if h.SMARTStatus.Value == nil || *h.SMARTStatus.Value != agentproto.SMARTPassed || h.Thresholds.State != agentproto.FactRead {
		t.Errorf("verdict %+v %+v", h.SMARTStatus, h.Thresholds)
	}
	if *h.Temperature.Value != 34 || *h.PowerOnHours.Value != 12345 || *h.ReallocatedSectors.Value != 16 ||
		*h.PendingSectors.Value != 8 || *h.UncorrectableSectors.Value != 0 {
		t.Errorf("facts %+v", h)
	}
	if len(h.Attributes) != 4 || !h.Attributes[1].PreFail() || *h.Attributes[1].Threshold != 10 || h.Attributes[1].Raw != 16 {
		t.Errorf("attributes %+v", h.Attributes)
	}
	// A failed status is the drive's threshold exceeded.
	failed := strings.Replace(smartctlATA, `"passed":true`, `"passed":false`, 1)
	if h, err = parseSmartctl([]byte(failed), 8); err != nil || *h.SMARTStatus.Value != agentproto.SMARTThresholdExceeded {
		t.Errorf("failed: %v %+v", err, h.SMARTStatus)
	}
}

func TestParseSmartctlNVMe(t *testing.T) {
	h, err := parseSmartctl([]byte(smartctlNVMe), 0)
	if err != nil {
		t.Fatal(err)
	}
	if h.Protocol != agentproto.ProtocolNVMe || *h.CriticalWarning.Value != 0 || *h.Temperature.Value != 41 || *h.Wear.Value != 3 ||
		*h.AvailableSpare.Value != 100 || *h.AvailableSpareThreshold.Value != 10 || *h.DataWritten.Value != 987654 ||
		*h.UnsafeShutdowns.Value != 12 || *h.DriveErrors.Value != 2 || *h.MediaErrors.Value != 0 || *h.PowerOnHours.Value != 4321 {
		t.Errorf("%+v", h)
	}
}

func TestParseSmartctlFailures(t *testing.T) {
	for name, c := range map[string]struct {
		out  string
		exit int
	}{
		"not JSON":       {"Smartctl open device: /dev/sdz failed", 2},
		"cannot open":    {`{"smartctl":{"exit_status":2}}`, 2},
		"command line":   {`{"smartctl":{"exit_status":1}}`, 1},
		"scsi":           {`{"smartctl":{"exit_status":0},"device":{"protocol":"SCSI"},"smart_status":{"passed":true},"temperature":{"current":30}}`, 0},
		"nvme no log":    {`{"smartctl":{"exit_status":0},"nvme_smart_health_information_log":{"temperature":30}}`, 0},
		"empty ata":      {`{"smartctl":{"exit_status":0},"ata_smart_attributes":{"table":[]}}`, 0},
		"exit in json":   {`{"smartctl":{"exit_status":2},"ata_smart_attributes":{"table":[{"id":5}]}}`, 0},
		"status in exit": {smartctlATA, 2},
	} {
		if h, err := parseSmartctl([]byte(c.out), c.exit); err == nil {
			t.Errorf("%s: read %+v", name, h)
		}
	}
}

func TestParseSmartctlAttributeLimits(t *testing.T) {
	var rows []string
	for i := 1; i <= agentproto.MaxAttributes+5; i++ {
		rows = append(rows, `{"id":`+strconv.Itoa(i)+`,"value":100,"worst":100,"thresh":0,"flags":{"value":0},"raw":{"value":281474976710655}}`)
	}
	h, err := parseSmartctl([]byte(`{"smartctl":{"exit_status":0},"ata_smart_attributes":{"table":[`+strings.Join(rows, ",")+`]}}`), 0)
	if err != nil || len(h.Attributes) != agentproto.MaxAttributes || h.Attributes[0].Raw != 1<<48-1 {
		t.Errorf("%v %d", err, len(h.Attributes))
	}
}

func TestUseSmartctlOnlyForDisksNotRead(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("tests the Linux layout") // Windows's names: TestSmartctlDevice
	}
	var asked []string
	r := &Reader{now: func() time.Time { return time.Unix(1700000000, 0) }}
	r.smartctl = func(_ context.Context, device string) ([]byte, int, error) {
		asked = append(asked, device)
		switch device {
		case "/dev/sdb":
			return []byte(smartctlATA), 4, nil
		case "/dev/sdc":
			return nil, 0, errors.New("exec: not found")
		}
		return []byte(`{"smartctl":{"exit_status":2}}`), 2, nil
	}
	rep := agentproto.HardwareReport{Disks: []agentproto.DiskHealth{
		{Name: "sda", Model: "Fine", Serial: "A", State: agentproto.FactRead, Protocol: agentproto.ProtocolATA},
		{Name: "sdb", Model: "Bridge", Serial: "B", State: agentproto.FactUnavailable, Reason: agentproto.ReasonUSBBridge},
		{Name: "sdc", Model: "Odd", Serial: "C", State: agentproto.FactUnavailable, Reason: agentproto.ReasonProtocolNotRead, Detail: "SAS"},
		{Name: "sdd", Model: "Raid", Serial: "D", State: agentproto.FactUnavailable, Reason: agentproto.ReasonRAIDController},
		{Name: "sde", Model: "Gone", Serial: "E", State: agentproto.FactUnavailable, Reason: agentproto.ReasonStorageDriver},
		{Name: "-oops", Model: "Evil", State: agentproto.FactUnavailable, Reason: agentproto.ReasonUSBBridge},
	}}
	r.useSmartctl(context.Background(), &rep)
	if strings.Join(asked, " ") != "/dev/sdb /dev/sdc /dev/sde" {
		t.Fatalf("asked %v", asked)
	}
	if d := rep.Disks[0]; d.Route == smartctlRoute {
		t.Errorf("a disk that was read was asked about: %+v", d)
	}
	if d := rep.Disks[1]; d.State != agentproto.FactRead || d.Route != smartctlRoute || d.Name != "sdb" || d.Model != "Bridge" || d.Serial != "B" || d.ReadAt.IsZero() {
		t.Errorf("read through smartctl: %+v", d)
	}
	if d := rep.Disks[2]; d.State != agentproto.FactUnavailable || d.Reason != agentproto.ReasonProtocolNotRead || !strings.Contains(d.Detail, "SAS smartctl: exec: not found") {
		t.Errorf("smartctl failed: %+v", d)
	}
	if d := rep.Disks[3]; d.Reason != agentproto.ReasonRAIDController {
		t.Errorf("a RAID volume was asked about: %+v", d)
	}
	if d := rep.Disks[4]; !strings.Contains(d.Detail, "could not read the device") {
		t.Errorf("exit status: %+v", d)
	}
}

func TestUseSmartctlWithoutOne(t *testing.T) {
	// With no runner and none installed there is nothing to do, and nothing
	// changes. (A machine that has smartctl is asked about no disk here.)
	rep := agentproto.HardwareReport{}
	(&Reader{}).useSmartctl(context.Background(), &rep)
	if len(rep.Disks) != 0 {
		t.Error("a disk appeared")
	}
	if plainDiskName("") || plainDiskName("sda/../x") || plainDiskName("-h") || plainDiskName(strings.Repeat("a", 33)) || !plainDiskName("nvme0n1") {
		t.Error("plainDiskName")
	}
}

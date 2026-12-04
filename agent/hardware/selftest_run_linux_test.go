//go:build linux

package hardware

import (
	"context"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// RunSelfTest through the reader's whole path: the inventory's disks, the
// platform's plan, the opened device.
func TestRunSelfTestThroughTheReader(t *testing.T) {
	root := machineTree(t, nil, "sda")
	devs := newDevices(t, root)
	drive := selfTestATA(t, ataSelfTestLogBytes(ataLogEntry{0x01, 0x00, 5}))
	devs.ata["sda"] = func(bool) (ataDevice, error) { return drive, nil }
	r, _ := newReader(root, devs)

	line := r.RunSelfTest(context.Background(), agentproto.DiskSelfTestParams{Action: agentproto.SelfTestShort, Disk: "sda"})
	ok, code, data := resultOf(t, line)
	if !ok || !data.Started || data.Disk != "sda" || !strings.HasPrefix(line, "The drive accepted the short self-test") {
		t.Fatalf("start: %v %q %+v\n%s", ok, code, data, line)
	}
	line = r.RunSelfTest(context.Background(), agentproto.DiskSelfTestParams{Action: agentproto.SelfTestLog, Disk: "sda"})
	ok, _, data = resultOf(t, line)
	if !ok || len(data.Entries) != 1 || data.Entries[0].Outcome != "passed" || !strings.Contains(line, "short test: passed, at 5 power-on hours") {
		t.Fatalf("log: %v %+v\n%s", ok, data, line)
	}
	// A disk the inventory does not list is not touched.
	if ok, code, _ := resultOf(t, r.RunSelfTest(context.Background(), agentproto.DiskSelfTestParams{Action: agentproto.SelfTestShort, Disk: "sdb"})); ok || code != "no_disk" {
		t.Errorf("an unlisted disk: %v %q", ok, code)
	}
	if devs.opened("sdb") != 0 {
		t.Error("an unlisted disk was opened")
	}
}

func TestRunSelfTestRefusals(t *testing.T) {
	root := machineTree(t, map[string]string{}, "sda")
	devs := newDevices(t, root)
	// The drive refuses the command: its refusal comes back in words, with the
	// code, and nothing else is tried.
	drive := selfTestATA(t, ataSelfTestLogBytes(ataLogEntry{0x01, 0x00, 5}))
	delete(drive.answers, ataSelfTestShort)
	devs.ata["sda"] = func(bool) (ataDevice, error) { return drive, nil }
	r, _ := newReader(root, devs)
	ok, code, _ := resultOf(t, r.RunSelfTest(context.Background(), agentproto.DiskSelfTestParams{Action: agentproto.SelfTestShort, Disk: "sda"}))
	if ok || code != agentproto.ReasonDeviceRefused {
		t.Errorf("a refusal: %v %q", ok, code)
	}
	// A disk that cannot be opened.
	delete(devs.ata, "sda")
	if ok, code, _ := resultOf(t, r.RunSelfTest(context.Background(), agentproto.DiskSelfTestParams{Action: agentproto.SelfTestLog, Disk: "sda"})); ok || code != agentproto.ReasonIOError {
		t.Errorf("an unopened disk: %v %q", ok, code)
	}
	// The job's own time running out ends the wait.
	stuck := make(chan struct{})
	devs.ata["sda"] = func(bool) (ataDevice, error) { <-stuck; return nil, nil }
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
	defer cancel()
	if ok, code, _ := resultOf(t, r.RunSelfTest(ctx, agentproto.DiskSelfTestParams{Action: agentproto.SelfTestLog, Disk: "sda"})); ok || code != "timeout" {
		t.Errorf("a stuck disk: %v %q", ok, code)
	}
	close(stuck)
}

func TestRunSelfTestNVMeAndPanics(t *testing.T) {
	root := machineTree(t, nil, "nvme0n1")
	devs := newDevices(t, root)
	nv := selfTestNVMe(t, 1<<4, nvmeSelfTestLogBytes(0, nvmeLogEntry{1, 0, 7}))
	devs.nvme["nvme0"] = func() nvmeDevice { return nv }
	r, _ := newReader(root, devs)
	ok, code, data := resultOf(t, r.RunSelfTest(context.Background(), agentproto.DiskSelfTestParams{Action: agentproto.SelfTestExtended, Disk: "nvme0n1"}))
	if !ok || !data.Started || len(nv.started) != 1 || nv.started[0] != nvmeSelfTestExtended {
		t.Fatalf("%v %q %+v %v", ok, code, data, nv.started)
	}
	// A panic in the transport ends the job with the agent's error, not the agent.
	devs.nvme["nvme0"] = func() nvmeDevice { panic("boom") }
	if ok, code, _ := resultOf(t, r.RunSelfTest(context.Background(), agentproto.DiskSelfTestParams{Action: agentproto.SelfTestLog, Disk: "nvme0n1"})); ok || code != "agent_error" {
		t.Errorf("a panic: %v %q", ok, code)
	}
}

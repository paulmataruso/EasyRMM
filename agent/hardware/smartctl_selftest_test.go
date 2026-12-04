package hardware

import (
	"os"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// The self-test facts of a disk read through smartctl: the latest completed
// test decides; a test running is skipped; a log with none is unsupported.
func TestParseSmartctlSelfTest(t *testing.T) {
	read := func(name string) agentproto.DiskHealth {
		b, err := os.ReadFile("testdata/" + name)
		if err != nil {
			t.Fatal(err)
		}
		h, err := parseSmartctl(b, 0)
		if err != nil {
			t.Fatal(err)
		}
		return h
	}
	// ATA: the running test is skipped, so the latest completed one, a pass.
	if h := read("smartctl-7.4-ata-selftest.json"); h.SelfTest.Value == nil || *h.SelfTest.Value != agentproto.SelfTestPassed || *h.SelfTestHours.Value != 9700 {
		t.Errorf("ata: %+v %+v", h.SelfTest, h.SelfTestHours)
	}
	// NVMe: the latest completed test had failed segments.
	if h := read("smartctl-7.4-nvme-selftest.json"); h.SelfTest.Value == nil || *h.SelfTest.Value != agentproto.SelfTestFailed || *h.SelfTestHours.Value != 480 {
		t.Errorf("nvme: %+v %+v", h.SelfTest, h.SelfTestHours)
	}
	// No log in the answer: no_self_test, never a pass.
	if h, err := parseSmartctl([]byte(smartctlATA), 0); err != nil || h.SelfTest.State != agentproto.FactUnsupported || h.SelfTest.Reason != agentproto.ReasonNoSelfTest {
		t.Errorf("none: %+v %v", h.SelfTest, err)
	}
}

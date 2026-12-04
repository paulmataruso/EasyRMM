package hardware

import (
	"context"
	"errors"
	"os"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func fixture(t *testing.T, name string) []byte {
	t.Helper()
	b, err := os.ReadFile("testdata/" + name)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestParseRAIDShowAll(t *testing.T) {
	ctls, err := parseRAIDShowAll(fixture(t, "storcli-call-show-all-degraded.json"))
	if err != nil || len(ctls) != 1 {
		t.Fatalf("%v %v", err, ctls)
	}
	c := ctls[0]
	if c.Index != 0 || c.Model != "AVAGO MegaRAID SAS 9361-8i" || c.Status != "Degraded" || c.Battery != "Optimal" || c.MemoryCorrectable != 3 || c.MemoryUncorrectable != 0 {
		t.Errorf("controller %+v", c)
	}
	if len(c.Volumes) != 2 || c.Volumes[0].ID != "0/0" || c.Volumes[0].Type != "RAID1" || c.Volumes[0].State != "Dgrd" || c.Volumes[1].State != "Optl" {
		t.Errorf("volumes %+v", c.Volumes)
	}
	if len(c.Drives) != 3 || c.Drives[1].Slot != "252:1" || c.Drives[1].State != "Offln" || c.Drives[0].Model != "ST1000NM0033-9ZM173" || c.Drives[0].MediaErrors != -1 {
		t.Errorf("drives %+v", c.Drives)
	}
}

func TestParseRAIDShowAllRefusals(t *testing.T) {
	for name, out := range map[string]string{
		"not json": "storcli: command not found",
		"failure":  `{"Controllers":[{"Command Status":{"Controller":0,"Status":"Failure","Description":"No Controller found"}}]}`,
	} {
		if _, err := parseRAIDShowAll([]byte(out)); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
	if c, err := parseRAIDShowAll([]byte(`{"Controllers":[]}`)); err != nil || len(c) != 0 {
		t.Errorf("none: %v %v", c, err)
	}
}

func TestApplyDriveDetails(t *testing.T) {
	ctls, _ := parseRAIDShowAll(fixture(t, "storcli-call-show-all-degraded.json"))
	applyDriveDetails(ctls, fixture(t, "storcli-call-eall-sall-show-all.json"))
	d := ctls[0].Drives
	if d[0].PredictiveFailures != 2 || !d[0].SMARTAlert || d[0].MediaErrors != 0 {
		t.Errorf("drive 0 %+v", d[0])
	}
	if d[1].MediaErrors != 41 || d[1].OtherErrors != 7 || d[1].SMARTAlert {
		t.Errorf("drive 1 %+v", d[1])
	}
	// A drive the detail does not list keeps -1: not known is never zero.
	if d[2].MediaErrors != -1 || d[2].PredictiveFailures != -1 {
		t.Errorf("drive 2 %+v", d[2])
	}
	applyDriveDetails(ctls, []byte("garbage"))
}

func TestUseRAIDToolSendsOnlyShowCommands(t *testing.T) {
	var asked []string
	r := &Reader{raidtool: func(_ context.Context, args ...string) ([]byte, error) {
		asked = append(asked, strings.Join(args, " "))
		if args[0] == "/call" {
			return fixture(t, "storcli-call-show-all-degraded.json"), nil
		}
		return fixture(t, "storcli-call-eall-sall-show-all.json"), nil
	}}
	var rep agentproto.HardwareReport
	r.useRAIDTool(context.Background(), &rep)
	if strings.Join(asked, "|") != "/call show all J|/call/eall/sall show all J" {
		t.Fatalf("asked %v", asked)
	}
	h := rep.HardwareRAID
	if h == nil || h.State != agentproto.FactRead || len(h.Controllers) != 1 || h.Controllers[0].Drives[1].MediaErrors != 41 {
		t.Errorf("%+v", h)
	}
}

func TestUseRAIDToolFailures(t *testing.T) {
	for name, c := range map[string]struct {
		out    string
		err    error
		reason string
	}{
		"cannot run": {"", errors.New("exec: permission denied"), agentproto.ReasonIOError},
		"bad answer": {"nope", nil, agentproto.ReasonBadAnswer},
	} {
		r := &Reader{raidtool: func(context.Context, ...string) ([]byte, error) { return []byte(c.out), c.err }}
		var rep agentproto.HardwareReport
		r.useRAIDTool(context.Background(), &rep)
		if h := rep.HardwareRAID; h == nil || h.State != agentproto.FactUnknown || h.Reason != c.reason {
			t.Errorf("%s: %+v", name, h)
		}
	}
}

func TestRAIDControllerBehind(t *testing.T) {
	if raidControllerBehind(&agentproto.HardwareReport{Disks: []agentproto.DiskHealth{{Reason: agentproto.ReasonUSBBridge}}}) {
		t.Error("a USB disk is not behind a controller")
	}
	if !raidControllerBehind(&agentproto.HardwareReport{Disks: []agentproto.DiskHealth{{Reason: agentproto.ReasonRAIDController}}}) {
		t.Error("a RAID volume is")
	}
}

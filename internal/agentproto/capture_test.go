package agentproto

import (
	"encoding/json"
	"strings"
	"testing"
)

const captureTestID = "6f1f3d0e-6f7e-4b0e-9a56-0123456789ab"

func goodCapture() CaptureRunParams {
	return CaptureRunParams{CaptureID: captureTestID, Interface: "eth0", DurationSeconds: 60, MaxBytes: CaptureMinBytes}
}

func TestCheckCapture(t *testing.T) {
	cases := []struct {
		name string
		mod  func(*CaptureRunParams)
		goos string
		want string // a part of the refusal; empty for accepted
	}{
		{"linux", func(*CaptureRunParams) {}, "linux", ""},
		{"id", func(p *CaptureRunParams) { p.CaptureID = "x" }, "linux", "id"},
		{"id dash", func(p *CaptureRunParams) { p.CaptureID = strings.Replace(captureTestID, "-", "_", 1) }, "linux", "id"},
		{"id hex", func(p *CaptureRunParams) { p.CaptureID = strings.Replace(captureTestID, "6f1f", "zzzz", 1) }, "linux", "id"},
		{"short", func(p *CaptureRunParams) { p.DurationSeconds = CaptureMinSeconds - 1 }, "linux", "duration"},
		{"long", func(p *CaptureRunParams) { p.DurationSeconds = CaptureMaxSeconds + 1 }, "linux", "duration"},
		{"min size", func(p *CaptureRunParams) { p.MaxBytes = CaptureMinBytes - 1 }, "linux", "size"},
		{"max size", func(p *CaptureRunParams) { p.MaxBytes = CaptureMaxBytes + 1 }, "linux", "size"},
		{"snap", func(p *CaptureRunParams) { p.SnapLen = 262145 }, "linux", "snap"},
		{"protocol", func(p *CaptureRunParams) { p.Protocol = "sctp" }, "linux", "protocol"},
		{"port", func(p *CaptureRunParams) { p.Port = 65536 }, "linux", "port"},
		{"interface empty", func(p *CaptureRunParams) { p.Interface = "" }, "linux", "interface"},
		{"interface option", func(p *CaptureRunParams) { p.Interface = "-w" }, "linux", "interface"},
		{"interface space", func(p *CaptureRunParams) { p.Interface = "eth 0" }, "linux", "interface"},
		{"host name", func(p *CaptureRunParams) { p.Host = "example.com" }, "linux", ""},
		{"host cidr", func(p *CaptureRunParams) { p.Host = "10.0.0.0/8" }, "linux", ""},
		{"host space", func(p *CaptureRunParams) { p.Host = "a b" }, "linux", "host"},
		{"host option", func(p *CaptureRunParams) { p.Host = "-x" }, "linux", "host"},
		{"bpf", func(p *CaptureRunParams) { p.BPF = "tcp port 80" }, "linux", ""},
		{"bpf long", func(p *CaptureRunParams) { p.BPF = strings.Repeat("a", 1025) }, "linux", "filter"},
		{"bpf newline", func(p *CaptureRunParams) { p.BPF = "tcp\nudp" }, "linux", "filter"},
		{"bpf and fields", func(p *CaptureRunParams) { p.BPF, p.Protocol = "tcp", "udp" }, "linux", "not both"},
		{"windows", func(p *CaptureRunParams) { p.Interface = "" }, "windows", ""},
		{"windows adapter", func(p *CaptureRunParams) { p.Interface = "43" }, "windows", ""},
		{"windows adapter name", func(p *CaptureRunParams) { p.Interface = "Ethernet" }, "windows", "interface"},
		{"windows bpf", func(p *CaptureRunParams) { p.Interface, p.BPF = "", "tcp" }, "windows", "Linux only"},
		{"windows host name", func(p *CaptureRunParams) { p.Interface, p.Host = "", "example.com" }, "windows", "IP address"},
		{"windows host ip", func(p *CaptureRunParams) { p.Interface, p.Host = "", "2001:db8::1" }, "windows", ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			p := goodCapture()
			c.mod(&p)
			err := CheckCapture(p, c.goos)
			switch {
			case c.want == "" && err != nil:
				t.Fatal(err)
			case c.want != "" && (err == nil || !strings.Contains(err.Error(), c.want)):
				t.Fatalf("%v, want %q", err, c.want)
			}
		})
	}
}

func TestCapturePaths(t *testing.T) {
	if PathCapture("a b") != "/api/agent/v1/captures/a%20b" {
		t.Error(PathCapture("a b"))
	}
	if PathCaptureData("x", 42) != "/api/agent/v1/captures/x/data?offset=42" || PathCaptureDone("x") != "/api/agent/v1/captures/x/done" {
		t.Error("the chunk and done paths")
	}
	if CaptureChunk != 4<<20 || MaxCaptureChunkBody <= CaptureChunk {
		t.Error("the chunk bounds")
	}
	var d CaptureDone
	if err := json.Unmarshal(CaptureDone{Size: 3, SHA256: "ab", Packets: 2, Ended: "size"}.Marshal(), &d); err != nil || d.Size != 3 || d.Ended != "size" || d.Error != "" {
		t.Errorf("%+v %v", d, err)
	}
}

package agentproto

import (
	"encoding/json"
	"net/url"
	"strconv"
)

// Packet capture (ADR-0110): the agent runs tcpdump (Linux) or pktmon
// (Windows) as native jobs, keeps the capture within its limits, and uploads
// the file to the server in gzip chunks that resume where the server stopped.

// CapCapture is the packet-capture native actions: a build without it has no
// handler, and the server makes a capture job only for an agent that lists it.
const CapCapture = "capture.v1"

// The native actions of packet capture.
const (
	// NativeCaptureInterfaces lists the interfaces a capture can use and says
	// whether the tool is present.
	NativeCaptureInterfaces = "capture.interfaces"
	// NativeCaptureRun captures, then uploads the file; it ends when the file
	// is on the server.
	NativeCaptureRun = "capture.run"
	// NativeCaptureVersion is the actions' version, which the result line
	// carries and the server checks.
	NativeCaptureVersion = 1
)

// The limits of a capture. The server checks them when a capture is asked
// for and the agent checks them again; the agent enforces them.
const (
	CaptureDefaultSeconds = 5 * 60
	CaptureMaxSeconds     = 60 * 60
	CaptureMinSeconds     = 5
	CaptureDefaultBytes   = 256 << 20
	CaptureMaxBytes       = 1 << 30
	CaptureMinBytes       = 1 << 20
	// CaptureHeadersSnap is the "headers only" snap length.
	CaptureHeadersSnap = 96
	// CaptureChunk is the size of one upload chunk before compression, and
	// MaxCaptureChunkBody what the server reads of a chunk's compressed body.
	CaptureChunk        = 4 << 20
	MaxCaptureChunkBody = CaptureChunk + 64<<10
	// CaptureUploadGrace is how long after the capture ends a job may still be uploading.
	CaptureUploadGrace = 20 * 60
)

// The states of a capture, as the agent's status call reports them.
const (
	CaptureStateStarting  = "starting"
	CaptureStateRunning   = "running"
	CaptureStateStopping  = "stopping"
	CaptureStateUploading = "uploading"
	CaptureStateReady     = "ready"
	CaptureStateFailed    = "failed"
	CaptureStateDeleted   = "deleted"
)

// CaptureRunParams are the parameters of NativeCaptureRun.
type CaptureRunParams struct {
	// CaptureID is the capture's id on the server.
	CaptureID string `json:"captureId"`
	// Interface is an id the interface list gave: a name on Linux ("eth0",
	// "any"), a component id on Windows, or "" for every adapter.
	Interface string `json:"interface"`
	// Host, Port and Protocol are the simple filter fields; they map to a BPF
	// expression on Linux and to pktmon filters on Windows. Empty: no filter.
	Host     string `json:"host,omitempty"`
	Port     int    `json:"port,omitempty"`
	Protocol string `json:"protocol,omitempty"` // tcp, udp, icmp
	// BPF is a raw capture filter. Linux only.
	BPF string `json:"bpf,omitempty"`
	// DurationSeconds and MaxBytes end the capture; SnapLen is the bytes kept
	// of each packet, 0 for the whole packet.
	DurationSeconds int   `json:"durationSeconds"`
	MaxBytes        int64 `json:"maxBytes"`
	SnapLen         int   `json:"snapLen"`
}

// CaptureInterface is one choice in the interface list.
type CaptureInterface struct {
	ID          string   `json:"id"`
	Name        string   `json:"name"`
	Description string   `json:"description,omitempty"`
	Addresses   []string `json:"addresses,omitempty"`
	Up          bool     `json:"up"`
}

// CaptureInterfacesResult is the data of a successful NativeCaptureInterfaces.
type CaptureInterfacesResult struct {
	Tool       string             `json:"tool"` // tcpdump or pktmon
	Present    bool               `json:"present"`
	Interfaces []CaptureInterface `json:"interfaces"`
}

// CaptureRunResult is the data of a successful NativeCaptureRun.
type CaptureRunResult struct {
	Bytes   int64  `json:"bytes"`
	SHA256  string `json:"sha256"`
	Packets int64  `json:"packets"`
	Ended   string `json:"ended"` // duration, size, stopped
}

// PathCapture is where the agent asks how its capture stands: the state the
// server wants it in and how many bytes of the file the server holds.
func PathCapture(id string) string { return "/api/agent/v1/captures/" + url.PathEscape(id) }

// PathCaptureData is where the agent posts one gzip chunk at an offset.
func PathCaptureData(id string, offset int64) string {
	return PathCapture(id) + "/data?offset=" + strconv.FormatInt(offset, 10)
}

// PathCaptureDone is where the agent says the file is complete, or the
// capture failed.
func PathCaptureDone(id string) string { return PathCapture(id) + "/done" }

// CaptureStatus is the server's answer to the agent's status call.
type CaptureStatus struct {
	State string `json:"state"`
	// Received is the length of the file the server holds, where an upload
	// resumes.
	Received int64 `json:"received"`
}

// CaptureDone closes a capture. With Error set the capture failed and the
// other fields are ignored.
type CaptureDone struct {
	Size    int64  `json:"size"`
	SHA256  string `json:"sha256"`
	Packets int64  `json:"packets"`
	Ended   string `json:"ended,omitempty"`
	Error   string `json:"error,omitempty"`
}

// Marshal is a convenience for tests and callers.
func (d CaptureDone) Marshal() []byte { b, _ := json.Marshal(d); return b }

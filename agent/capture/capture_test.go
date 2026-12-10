//go:build !windows

package capture

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

const testID = "6f1f3d0e-6f7e-4b0e-9a56-0123456789ab"

type fakeServer struct {
	mu       sync.Mutex
	state    string
	file     bytes.Buffer
	failNext int // chunk failures to inject
	done     *agentproto.CaptureDone
	chunks   int
	statusN  int
}

func (f *fakeServer) Status(_ context.Context, _ string) (agentproto.CaptureStatus, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.statusN++
	st := f.state
	if st == "" {
		st = agentproto.CaptureStateRunning
	}
	return agentproto.CaptureStatus{State: st, Received: int64(f.file.Len())}, nil
}

func (f *fakeServer) Chunk(_ context.Context, _ string, offset int64, gz []byte) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.failNext > 0 {
		f.failNext--
		return errors.New("connection reset")
	}
	if offset != int64(f.file.Len()) {
		return errors.New("offset")
	}
	zr, err := gzip.NewReader(bytes.NewReader(gz))
	if err != nil {
		return err
	}
	b, err := io.ReadAll(zr)
	if err != nil {
		return err
	}
	f.file.Write(b)
	f.chunks++
	return nil
}

func (f *fakeServer) Done(_ context.Context, _ string, d agentproto.CaptureDone) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.done = &d
	return nil
}

func (f *fakeServer) setState(s string) { f.mu.Lock(); f.state = s; f.mu.Unlock() }

func script(t *testing.T, name, body string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(p, []byte("#!/bin/sh\n"+body), 0o700); err != nil { //nolint:gosec // a test script
		t.Fatal(err)
	}
	return p
}

const fakeTcpdump = `
while [ $# -gt 0 ]; do case "$1" in -w) f="$2"; shift;; esac; shift; done
trap 'echo "7 packets captured" >&2; exit 0' INT TERM
: > "$f"
while true; do head -c ${FAKE_CHUNK:-50000} /dev/zero >> "$f"; sleep 0.05; done
`

func newManager(t *testing.T, srv Server) *Manager {
	t.Helper()
	return &Manager{Dir: filepath.Join(t.TempDir(), "capture"), Server: srv, GOOS: "linux",
		PollEvery: 50 * time.Millisecond, StopGrace: 2 * time.Second, RetryDelay: time.Millisecond}
}

func params() agentproto.CaptureRunParams {
	return agentproto.CaptureRunParams{CaptureID: testID, Interface: "eth0", DurationSeconds: 60, MaxBytes: agentproto.CaptureMinBytes, SnapLen: 0}
}

func decode(t *testing.T, line string) (ok bool, data json.RawMessage, msg string) {
	t.Helper()
	body, found := strings.CutPrefix(strings.TrimSpace(line), agentproto.NativeResultPrefix)
	if !found {
		t.Fatalf("not a result line: %q", line)
	}
	var env struct {
		OK    bool            `json:"ok"`
		Data  json.RawMessage `json:"data"`
		Error struct{ Message string }
	}
	if err := json.Unmarshal([]byte(body), &env); err != nil {
		t.Fatal(err)
	}
	return env.OK, env.Data, env.Error.Message
}

func TestSizeCapStopsAndUploads(t *testing.T) {
	srv := &fakeServer{failNext: 2}
	m := newManager(t, srv)
	m.Tcpdump = script(t, "tcpdump", fakeTcpdump)
	line := m.Run(context.Background(), params())
	ok, data, msg := decode(t, line)
	if !ok {
		t.Fatalf("capture failed: %s", msg)
	}
	var res agentproto.CaptureRunResult
	_ = json.Unmarshal(data, &res)
	if res.Ended != "size" || res.Packets != 7 {
		t.Fatalf("ended %q packets %d", res.Ended, res.Packets)
	}
	if res.Bytes < agentproto.CaptureMinBytes {
		t.Fatalf("the cap was not reached: %d", res.Bytes)
	}
	sum := sha256.Sum256(srv.file.Bytes())
	if hex.EncodeToString(sum[:]) != res.SHA256 || int64(srv.file.Len()) != res.Bytes {
		t.Fatal("the uploaded file differs from the capture")
	}
	if srv.done == nil || srv.done.Error != "" || srv.done.SHA256 != res.SHA256 {
		t.Fatalf("done: %+v", srv.done)
	}
	if entries, _ := os.ReadDir(m.Dir); len(entries) != 0 {
		t.Fatal("the capture folder was not removed")
	}
}

func TestDurationEndsCapture(t *testing.T) {
	srv := &fakeServer{}
	m := newManager(t, srv)
	m.Tcpdump = script(t, "tcpdump", fakeTcpdump)
	p := params()
	p.DurationSeconds = agentproto.CaptureMinSeconds
	p.MaxBytes = agentproto.CaptureMaxBytes
	m.Unit = 20 * time.Millisecond
	ok, data, msg := decode(t, m.Run(context.Background(), p))
	if !ok {
		t.Fatal(msg)
	}
	var res agentproto.CaptureRunResult
	_ = json.Unmarshal(data, &res)
	if res.Ended != "duration" || res.Bytes == 0 {
		t.Fatalf("%+v", res)
	}
}

func TestCancelledJobFails(t *testing.T) {
	srv := &fakeServer{}
	m := newManager(t, srv)
	m.Tcpdump = script(t, "tcpdump", fakeTcpdump)
	p := params()
	p.MaxBytes = agentproto.CaptureMaxBytes
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	if ok, _, _ := decode(t, m.Run(ctx, p)); ok {
		t.Fatal("a canceled job must not report success")
	}
	if srv.done == nil || srv.done.Error == "" {
		t.Fatal("the server was not told the capture failed")
	}
}

func TestServerStopEndsCapture(t *testing.T) {
	srv := &fakeServer{}
	m := newManager(t, srv)
	m.Tcpdump = script(t, "tcpdump", fakeTcpdump)
	p := params()
	p.MaxBytes = agentproto.CaptureMaxBytes
	go func() {
		time.Sleep(400 * time.Millisecond)
		srv.setState(agentproto.CaptureStateStopping)
	}()
	line := m.Run(context.Background(), p)
	ok, data, msg := decode(t, line)
	if !ok {
		t.Fatal(msg)
	}
	var res agentproto.CaptureRunResult
	_ = json.Unmarshal(data, &res)
	if res.Ended != "stopped" || res.Bytes == 0 {
		t.Fatalf("%+v", res)
	}
}

func TestTcpdumpFailureIsReported(t *testing.T) {
	srv := &fakeServer{}
	m := newManager(t, srv)
	m.Tcpdump = script(t, "tcpdump", "echo 'tcpdump: eth0: No such device exists' >&2\nexit 1\n")
	ok, _, msg := decode(t, m.Run(context.Background(), params()))
	if ok || !strings.Contains(msg, "No such device") {
		t.Fatalf("%v %q", ok, msg)
	}
	if srv.done == nil || !strings.Contains(srv.done.Error, "No such device") {
		t.Fatalf("done: %+v", srv.done)
	}
}

func TestOneCaptureAtATime(t *testing.T) {
	m := newManager(t, &fakeServer{})
	m.running.Store(true)
	ok, _, msg := decode(t, m.Run(context.Background(), params()))
	if ok || !strings.Contains(msg, "already running") {
		t.Fatalf("%v %q", ok, msg)
	}
}

func TestMissingTcpdumpInstalls(t *testing.T) {
	srv := &fakeServer{}
	m := newManager(t, srv)
	m.Install = func(context.Context) error { return errors.New("no package manager") }
	t.Setenv("PATH", t.TempDir())
	ok, _, msg := decode(t, m.Run(context.Background(), params()))
	if ok || !strings.Contains(msg, "could not be installed") {
		t.Fatalf("%v %q", ok, msg)
	}
}

func TestResumeFromServerOffset(t *testing.T) {
	srv := &fakeServer{}
	dir := t.TempDir()
	path := filepath.Join(dir, "f.pcap")
	data := bytes.Repeat([]byte("0123456789"), agentproto.CaptureChunk/10*2+7)
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
	// The server already holds the first chunk.
	srv.file.Write(data[:agentproto.CaptureChunk])
	m := newManager(t, srv)
	if err := m.upload(context.Background(), testID, path, int64(len(data))); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(srv.file.Bytes(), data) {
		t.Fatal("the resumed upload is not the file")
	}
	if srv.chunks != 2 {
		t.Fatalf("chunks sent: %d", srv.chunks)
	}
}

func TestUploadGivesUpAfterRepeatedFailures(t *testing.T) {
	srv := &fakeServer{failNext: 100}
	path := filepath.Join(t.TempDir(), "f.pcap")
	_ = os.WriteFile(path, []byte("abc"), 0o600)
	m := newManager(t, srv)
	if err := m.upload(context.Background(), testID, path, 3); err == nil {
		t.Fatal("an upload that never works must fail")
	}
	srv.setState(agentproto.CaptureStateDeleted)
	srv.failNext = 0
	if err := m.upload(context.Background(), testID, path, 3); err == nil || !strings.Contains(err.Error(), "dropped") {
		t.Fatalf("%v", err)
	}
}

const fakePktmon = `
case "$1" in
status) if [ -f "$0.running" ]; then echo "Collected Data: Packet counters"; else echo "Packet Monitor is not running."; fi;;
filter) echo "$@" >> "$0.log";;
start) touch "$0.running"; echo "$@" >> "$0.log";;
stop) rm -f "$0.running"; echo stop >> "$0.log";;
etl2pcap) head -c 5000 /dev/zero > "$4"; echo "Packets total:       42";;
esac
`

func TestPktmonCapture(t *testing.T) {
	srv := &fakeServer{}
	m := newManager(t, srv)
	m.GOOS = "windows"
	m.Pktmon = script(t, "pktmon", fakePktmon)
	p := params()
	p.Interface, p.Host, p.Port, p.Protocol, p.MaxBytes = "3", "10.1.2.3", 443, "tcp", 5<<20
	go func() { time.Sleep(300 * time.Millisecond); srv.setState(agentproto.CaptureStateStopping) }()
	ok, data, msg := decode(t, m.Run(context.Background(), p))
	if !ok {
		t.Fatal(msg)
	}
	var res agentproto.CaptureRunResult
	_ = json.Unmarshal(data, &res)
	if res.Packets != 42 || res.Bytes != 5000 {
		t.Fatalf("%+v", res)
	}
	log, _ := os.ReadFile(m.Pktmon + ".log")
	for _, want := range []string{"filter add EasyRMM -i 10.1.2.3 -p 443 -t TCP", "--comp 3", "--file-size 5", "--log-mode circular", "--pkt-size 0", "stop"} {
		if !strings.Contains(string(log), want) {
			t.Fatalf("pktmon was not called with %q:\n%s", want, log)
		}
	}
}

func TestPktmonRefusesWhenAlreadyRunning(t *testing.T) {
	m := newManager(t, &fakeServer{})
	m.GOOS = "windows"
	m.Pktmon = script(t, "pktmon", fakePktmon)
	_ = os.WriteFile(m.Pktmon+".running", nil, 0o600)
	ok, _, msg := decode(t, m.Run(context.Background(), params2win()))
	if ok || !strings.Contains(msg, "already running") {
		t.Fatalf("%v %q", ok, msg)
	}
}

func params2win() agentproto.CaptureRunParams {
	p := params()
	p.Interface = ""
	return p
}

func TestInterfaces(t *testing.T) {
	m := newManager(t, nil)
	m.Tcpdump = "/bin/true"
	r := m.Interfaces(context.Background())
	if r.Tool != "tcpdump" || !r.Present || len(r.Interfaces) < 2 || r.Interfaces[0].ID != "any" {
		t.Fatalf("%+v", r)
	}
	m.GOOS = "windows"
	m.Pktmon = script(t, "pktmon", "cat <<'EOF'\n\nNetwork Adapters:\n   Id MAC Address       Name\n   -- -----------       ----\n    3 00-50-56-9E-AE-79 Intel(R) 82574L Gigabit Network Connection \n   43 00-15-5D-00-57-00 vEthernet (X)\nEOF\n")
	w := m.Interfaces(context.Background())
	if w.Tool != "pktmon" || !w.Present || len(w.Interfaces) != 3 || w.Interfaces[1].ID != "3" || w.Interfaces[1].Name != "Intel(R) 82574L Gigabit Network Connection" {
		t.Fatalf("%+v", w)
	}
	var out agentproto.CaptureInterfacesResult
	body := strings.TrimPrefix(strings.TrimSpace(m.InterfacesJob(context.Background(), nil)), agentproto.NativeResultPrefix)
	var env struct{ Data json.RawMessage }
	if json.Unmarshal([]byte(body), &env) != nil || json.Unmarshal(env.Data, &out) != nil || len(out.Interfaces) != 3 {
		t.Fatal("the job's result is not the list")
	}
}

func TestCheck(t *testing.T) {
	good := params()
	cases := []struct {
		name string
		mod  func(*agentproto.CaptureRunParams)
		goos string
		want string
	}{
		{"ok", func(*agentproto.CaptureRunParams) {}, "linux", ""},
		{"id", func(p *agentproto.CaptureRunParams) { p.CaptureID = "x" }, "linux", "id"},
		{"short", func(p *agentproto.CaptureRunParams) { p.DurationSeconds = 1 }, "linux", "duration"},
		{"long", func(p *agentproto.CaptureRunParams) { p.DurationSeconds = 99999 }, "linux", "duration"},
		{"small", func(p *agentproto.CaptureRunParams) { p.MaxBytes = 10 }, "linux", "size"},
		{"big", func(p *agentproto.CaptureRunParams) { p.MaxBytes = 2 << 30 }, "linux", "size"},
		{"snap", func(p *agentproto.CaptureRunParams) { p.SnapLen = -1 }, "linux", "snap"},
		{"proto", func(p *agentproto.CaptureRunParams) { p.Protocol = "sctp" }, "linux", "protocol"},
		{"port", func(p *agentproto.CaptureRunParams) { p.Port = 70000 }, "linux", "port"},
		{"iface option", func(p *agentproto.CaptureRunParams) { p.Interface = "-w" }, "linux", "interface"},
		{"iface none", func(p *agentproto.CaptureRunParams) { p.Interface = "" }, "linux", "interface"},
		{"host", func(p *agentproto.CaptureRunParams) { p.Host = "a b" }, "linux", "host"},
		{"host dash", func(p *agentproto.CaptureRunParams) { p.Host = "-x" }, "linux", "host"},
		{"bpf newline", func(p *agentproto.CaptureRunParams) { p.BPF = "tcp\nudp" }, "linux", "filter"},
		{"bpf and fields", func(p *agentproto.CaptureRunParams) { p.BPF, p.Port = "tcp", 80 }, "linux", "not both"},
		{"win bpf", func(p *agentproto.CaptureRunParams) { p.Interface, p.BPF = "", "tcp" }, "windows", "Linux only"},
		{"win name host", func(p *agentproto.CaptureRunParams) { p.Interface, p.Host = "", "example.com" }, "windows", "IP address"},
		{"win cidr", func(p *agentproto.CaptureRunParams) { p.Interface, p.Host = "3", "10.0.0.0/24" }, "windows", ""},
		{"win iface", func(p *agentproto.CaptureRunParams) { p.Interface = "x" }, "windows", "interface"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			p := good
			c.mod(&p)
			err := Check(p, c.goos)
			switch {
			case c.want == "" && err != nil:
				t.Fatal(err)
			case c.want != "" && (err == nil || !strings.Contains(err.Error(), c.want)):
				t.Fatalf("%v, want %q", err, c.want)
			}
		})
	}
}

func TestFiltersAndArgs(t *testing.T) {
	p := params()
	p.Host, p.Port, p.Protocol = "10.0.0.0/24", 53, "udp"
	if got := bpfExpr(p); got != "net 10.0.0.0/24 and port 53 and udp" {
		t.Fatal(got)
	}
	args := tcpdumpArgs(p, "/x.pcap")
	if args[len(args)-2] != "--" || args[len(args)-1] != "net 10.0.0.0/24 and port 53 and udp" {
		t.Fatalf("%v", args)
	}
	if got := tcpdumpArgs(params(), "/x"); strings.Contains(strings.Join(got, " "), "--") {
		t.Fatal("no filter, no --")
	}
	p2 := params()
	p2.BPF = "tcp[13] & 2 != 0"
	if bpfExpr(p2) != p2.BPF {
		t.Fatal("raw bpf")
	}
	if len(filterArgs(params())) != 0 {
		t.Fatal("no filter")
	}
	icmp := params()
	icmp.Protocol = "icmp"
	if f := filterArgs(icmp); len(f) != 2 || f[1][len(f[1])-1] != "ICMPv6" {
		t.Fatalf("%v", f)
	}
	udp := params()
	udp.Port = 53
	if f := filterArgs(udp); len(f) != 1 || strings.Contains(strings.Join(f[0], " "), "-t") {
		t.Fatalf("%v", f)
	}
}

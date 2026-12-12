package capture

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

func TestClean(t *testing.T) {
	ok := []struct {
		name string
		in   Request
		want string // JSON of the cleaned params
	}{
		{"status", Request{Method: "status"}, `{}`},
		{"summary", Request{Method: MethodSummary, Params: map[string]any{"x": 1}}, `{}`},
		{"frames default", Request{Method: "frames"}, `{"limit":500}`},
		{"frames", Request{Method: "frames", Params: map[string]any{"filter": "tcp.port==80", "skip": 10.0, "limit": 20.0, "file": "/etc/passwd"}}, `{"filter":"tcp.port==80","limit":20,"skip":10}`},
		{"frames skip 0 and limit 0", Request{Method: "frames", Params: map[string]any{"skip": 0.0, "limit": 0.0}}, `{"limit":500}`},
		{"frames capped", Request{Method: "frames", Params: map[string]any{"limit": 100000.0}}, `{"limit":500}`},
		{"frame", Request{Method: "frame", Params: map[string]any{"frame": 7.0, "bytes": false}}, `{"bytes":true,"frame":7,"proto":true}`},
		{"check filter", Request{Method: "check", Params: map[string]any{"filter": "ip.addr == 1.2.3.4"}}, `{"filter":"ip.addr == 1.2.3.4"}`},
		{"check field", Request{Method: "check", Params: map[string]any{"field": "tcp.srcport"}}, `{"field":"tcp.srcport"}`},
		{"complete", Request{Method: "complete", Params: map[string]any{"field": "http.req"}}, `{"field":"http.req"}`},
		{"complete empty", Request{Method: "complete", Params: map[string]any{"field": ""}}, `{"field":""}`},
		{"follow", Request{Method: "follow", Params: map[string]any{"follow": "TCP", "filter": "tcp.stream eq 0"}}, `{"filter":"tcp.stream eq 0","follow":"TCP"}`},
	}
	for _, c := range ok {
		t.Run(c.name, func(t *testing.T) {
			got, err := Clean(c.in)
			if err != nil {
				t.Fatal(err)
			}
			b, _ := json.Marshal(got.Params)
			if string(b) != c.want {
				t.Fatalf("%s, want %s", b, c.want)
			}
		})
	}
	bad := []Request{
		{Method: "load", Params: map[string]any{"file": "/etc/passwd"}},
		{Method: "setconf"}, {Method: "download"}, {Method: "dumpconf"}, {Method: "bye"}, {Method: ""},
		{Method: "frames", Params: map[string]any{"filter": 5.0}},
		{Method: "frames", Params: map[string]any{"filter": strings.Repeat("a", 3000)}},
		{Method: "frames", Params: map[string]any{"skip": -1.0}},
		{Method: "frames", Params: map[string]any{"skip": 1.5}},
		{Method: "frames", Params: map[string]any{"limit": "9"}},
		{Method: "frame"}, {Method: "frame", Params: map[string]any{"frame": 0.0}}, {Method: "frame", Params: map[string]any{"frame": "x"}},
		{Method: "check"}, {Method: "check", Params: map[string]any{"field": "a b"}},
		{Method: "complete", Params: map[string]any{"field": "../x"}},
		{Method: "follow", Params: map[string]any{"follow": "TCP"}},
		{Method: "follow", Params: map[string]any{"follow": "T C P", "filter": "x"}},
		{Method: "frames", Params: map[string]any{"filter": "a\x00b"}},
	}
	for i, r := range bad {
		if _, err := Clean(r); err == nil || !errors.Is(err, apperr.ErrInvalid) {
			t.Errorf("%d %q: %v", i, r.Method, err)
		}
	}
}

// fakeSharkd answers like sharkd on a connection: load, then anything.
func fakeSharkd(t *testing.T, conn net.Conn, loaded *[]string) {
	t.Helper()
	defer func() { _ = conn.Close() }()
	r := bufio.NewReader(conn)
	for {
		line, err := r.ReadBytes('\n')
		if err != nil {
			return
		}
		var req struct {
			ID     int            `json:"id"`
			Method string         `json:"method"`
			Params map[string]any `json:"params"`
		}
		_ = json.Unmarshal(line, &req)
		switch req.Method {
		case "load":
			*loaded = append(*loaded, req.Params["file"].(string))
			_, _ = conn.Write([]byte(`{"jsonrpc":"2.0","id":` + itoa(req.ID) + `,"result":{"status":"OK"}}` + "\n"))
		case "check":
			_, _ = conn.Write([]byte(`{"jsonrpc":"2.0","id":` + itoa(req.ID) + `,"error":{"code":-5001,"message":"Filter invalid - Unexpected end of filter expression."}}` + "\n"))
		case "hang":
			return
		default:
			// A stray line first: only the reply with our id counts.
			_, _ = conn.Write([]byte(`{"note":"x","id":0}` + "\n"))
			_, _ = conn.Write([]byte(`{"jsonrpc":"2.0","id":` + itoa(req.ID) + `,"result":{"frames":3}}` + "\n"))
		}
	}
}

func itoa(i int) string { b, _ := json.Marshal(i); return string(b) }

func TestViewerSessions(t *testing.T) {
	var loaded []string
	v := NewViewer("")
	v.Max = 2
	v.Dial = func(context.Context) (net.Conn, error) {
		a, b := net.Pipe()
		go fakeSharkd(t, b, &loaded)
		return a, nil
	}
	ctx := context.Background()
	id1, id2, id3 := uuid.New(), uuid.New(), uuid.New()
	res, err := v.Do(ctx, id1, "/srv/data/captures/"+id1.String()+".cap", Request{Method: "status"})
	if err != nil || string(res) != `{"frames":3}` {
		t.Fatalf("%s %v", res, err)
	}
	if len(loaded) != 1 || loaded[0] != "/captures/"+id1.String()+".cap" {
		t.Fatalf("sharkd was told to load %v", loaded)
	}
	// The same capture reuses its session.
	if _, err := v.Do(ctx, id1, "/x/"+id1.String()+".cap", Request{Method: MethodSummary}); err != nil || len(loaded) != 1 {
		t.Fatalf("%v %v", err, loaded)
	}
	// A filter sharkd refuses is the person's error and the session stays.
	_, err = v.Do(ctx, id1, "/x/a.cap", Request{Method: "check", Params: map[string]any{"filter": "tcp.port=="}})
	var ve *ViewerError
	if !errors.As(err, &ve) || ve.Code != -5001 || v.Open() != 1 {
		t.Fatalf("%v open=%d", err, v.Open())
	}
	if _, err := v.Do(ctx, id2, "/x/b.cap", Request{Method: "status"}); err != nil {
		t.Fatal(err)
	}
	// Past the limit, a third capture waits.
	if _, err := v.Do(ctx, id3, "/x/c.cap", Request{Method: "status"}); err == nil || !errors.Is(err, apperr.Unavailable("viewer_busy", "")) {
		t.Fatalf("%v", err)
	}
	v.Close(id2)
	if _, err := v.Do(ctx, id3, "/x/c.cap", Request{Method: "status"}); err != nil {
		t.Fatal(err)
	}
	// Idle sessions are closed.
	now := time.Now()
	v.now = func() time.Time { return now.Add(11 * time.Minute) }
	v.Sweep()
	if v.Open() != 0 {
		t.Fatalf("idle sessions left: %d", v.Open())
	}
	var nilViewer *Viewer
	nilViewer.Close(id1) // a service without a viewer
}

func TestViewerUnavailable(t *testing.T) {
	v := NewViewer(filepath.Join(t.TempDir(), "none.sock"))
	if _, err := v.Do(context.Background(), uuid.New(), "/x/a.cap", Request{Method: "status"}); err == nil || !errors.Is(err, apperr.Unavailable("viewer_unavailable", "")) {
		t.Fatalf("%v", err)
	}
	// A connection that dies mid-request drops the session.
	v.Dial = func(context.Context) (net.Conn, error) {
		a, b := net.Pipe()
		var loaded []string
		go fakeSharkd(t, b, &loaded)
		return a, nil
	}
	id := uuid.New()
	if _, err := v.Do(context.Background(), id, "/x/a.cap", Request{Method: "hang"}); err == nil || errors.As(err, new(*ViewerError)) {
		t.Fatalf("%v", err)
	}
	if v.Open() != 0 {
		t.Fatal("a dead session was kept")
	}
}

// TestRealSharkd runs the real sharkd, as the pcapview container does, over a
// Unix socket, on a fixture with DNS and HTTP over TCP.
func TestRealSharkd(t *testing.T) {
	bin, err := exec.LookPath("sharkd")
	if err != nil {
		t.Skip("sharkd is not installed")
	}
	dir := t.TempDir()
	if err := os.Chmod(dir, 0o755); err != nil { //nolint:gosec // a test folder sharkd must read
		t.Fatal(err)
	}
	src, err := os.ReadFile("testdata/sample.pcap")
	if err != nil {
		t.Fatal(err)
	}
	id := uuid.New()
	file := filepath.Join(dir, id.String()+".cap")
	if err := os.WriteFile(file, src, 0o644); err != nil { //nolint:gosec // a test file sharkd must read
		t.Fatal(err)
	}
	sock := filepath.Join(dir, "sharkd.sock")
	cmd := exec.Command(bin, "unix:"+sock) //nolint:gosec // the sharkd on the PATH, in a test
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cmd.Process.Kill(); _ = cmd.Wait() })
	for i := 0; i < 50; i++ {
		if _, err := os.Stat(sock); err == nil {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	v := NewViewer(sock)
	v.Prefix = dir
	ctx := context.Background()
	do := func(method string, params map[string]any) json.RawMessage {
		t.Helper()
		req, err := Clean(Request{Method: method, Params: params})
		if err != nil {
			t.Fatal(err)
		}
		res, err := v.Do(ctx, id, file, req)
		if err != nil {
			t.Fatalf("%s: %v", method, err)
		}
		return res
	}
	var status struct {
		Frames  int      `json:"frames"`
		Columns []string `json:"columns"`
	}
	_ = json.Unmarshal(do("status", nil), &status)
	if status.Frames != 8 || len(status.Columns) < 7 || status.Columns[2] != "Source" {
		t.Fatalf("%+v", status)
	}
	var rows []struct {
		C   []string `json:"c"`
		Num int      `json:"num"`
	}
	_ = json.Unmarshal(do("frames", map[string]any{"filter": "dns"}), &rows)
	if len(rows) != 2 || rows[0].C[4] != "DNS" || !strings.Contains(rows[0].C[6], "example.com") {
		t.Fatalf("%+v", rows)
	}
	_ = json.Unmarshal(do("frames", map[string]any{"filter": "dns", "skip": 0.0, "limit": 5.0}), &rows)
	if len(rows) != 2 {
		t.Fatalf("skip 0: %+v", rows)
	}
	_ = json.Unmarshal(do("frames", map[string]any{"filter": "http", "skip": 1.0, "limit": 5.0}), &rows)
	if len(rows) != 1 || rows[0].Num != 7 {
		t.Fatalf("skip: %+v", rows)
	}
	var frame struct {
		Tree  []struct{ L, F string } `json:"tree"`
		Bytes string                  `json:"bytes"`
	}
	_ = json.Unmarshal(do("frame", map[string]any{"frame": 7.0}), &frame)
	if len(frame.Tree) < 5 || frame.Bytes == "" || !strings.HasPrefix(frame.Tree[0].L, "Frame 7") {
		t.Fatalf("%+v", frame.Tree)
	}
	if string(do("check", map[string]any{"filter": "tcp.port==80"})) != `{"status":"OK"}` {
		t.Fatal("a good filter was refused")
	}
	_, err = v.Do(ctx, id, file, Request{Method: "check", Params: map[string]any{"filter": "tcp.port=="}})
	var ve *ViewerError
	if !errors.As(err, &ve) || !strings.Contains(ve.Message, "Filter invalid") {
		t.Fatalf("a bad filter: %v", err)
	}
	if !strings.Contains(string(do("complete", map[string]any{"field": "http.req"})), "http.request.method") {
		t.Fatal("no completion")
	}
	var fol struct {
		Payloads []struct{ D string } `json:"payloads"`
	}
	_ = json.Unmarshal(do("follow", map[string]any{"follow": "TCP", "filter": "tcp.stream eq 0"}), &fol)
	if len(fol.Payloads) != 2 {
		t.Fatalf("follow: %+v", fol)
	}
	if !strings.Contains(string(do(MethodSummary, nil)), "dns") {
		t.Fatal("no protocol list")
	}
	// A file that is not a capture is a clear error, not a hang.
	bad := filepath.Join(dir, uuid.NewString()+".cap")
	_ = os.WriteFile(bad, []byte("not a capture"), 0o644) //nolint:gosec // a test file sharkd must read
	if _, err := v.Do(ctx, uuid.New(), bad, Request{Method: "status"}); err == nil || !errors.Is(err, apperr.Unavailable("viewer_load", "")) {
		t.Fatalf("a bad file: %v", err)
	}
	v.Close(id)
}

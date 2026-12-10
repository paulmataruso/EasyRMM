//go:build integration

package app_test

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"net/http"
	"os"
	osexec "os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/capture"
	agentclient "github.com/paulmataruso/easyrmm/agent/client"
	agentjobs "github.com/paulmataruso/easyrmm/agent/jobs"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// clientServer adapts the agent's signed client to capture.Server, as the
// agent's main package does.
type clientServer struct{ c *agentclient.Client }

func (s clientServer) Status(ctx context.Context, id string) (agentproto.CaptureStatus, error) {
	return s.c.CaptureStatus(ctx, id)
}
func (s clientServer) Chunk(ctx context.Context, id string, off int64, gz []byte) error {
	return s.c.CaptureChunk(ctx, id, off, gz)
}
func (s clientServer) Done(ctx context.Context, id string, d agentproto.CaptureDone) error {
	return s.c.CaptureDone(ctx, id, d)
}

// TestCaptureAPI runs a whole capture: the console starts it, the real agent
// code runs a stand-in tcpdump and uploads through its signed client, the
// console stops it, downloads it and opens it in a real sharkd.
func TestCaptureAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, secret := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var hq idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ", "timezone": "UTC"}, &hq)
	var token struct {
		Secret string `json:"secret"`
	}
	admin.expect(http.StatusCreated, "POST", "/api/v1/sites/"+hq.ID+"/enrollment-tokens", map[string]any{"name": "Cap", "expiresInDays": 1}, &token)
	ctx := context.Background()
	ac := h.agentClient()
	key := newKey(t)
	enr, err := ac.Enroll(ctx, token.Secret, key.Public().(ed25519.PublicKey), facts("cap-01"))
	if err != nil {
		t.Fatal(err)
	}
	ac.SetIdentity(enr.DeviceID, key)
	if _, err := ac.Heartbeat(ctx, agentproto.HeartbeatRequest{Facts: facts("cap-01"), Accepts: agentjobs.Accepts()}); err != nil {
		t.Fatal(err)
	}
	device := "/api/v1/devices/" + enr.DeviceID
	body := map[string]any{"interfaceId": "eth0", "host": "93.184.216.34", "protocol": "tcp", "durationSeconds": 60, "maxBytes": 4 << 20}

	// A technician may not capture or read captures; nobody without a step-up starts one.
	invite(t, h, admin, "tess@acme.example", []map[string]any{{"role": "technician", "organizationId": acme}})
	tech := h.client()
	tech.signIn("tess@acme.example", "a long and unusual passphrase", "")
	wantStatus(t, tech.do("GET", device+"/captures", nil), http.StatusForbidden, "")
	wantStatus(t, tech.do("GET", device+"/capture/interfaces", nil), http.StatusForbidden, "")
	wantStatus(t, admin.do("POST", device+"/captures", body), http.StatusUnauthorized, "step_up_required")
	admin.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, secret, time.Now().Add(30*time.Second))}, nil)

	// The interface list is asked of the agent.
	admin.expect(http.StatusAccepted, "POST", device+"/capture/interfaces/refresh", map[string]any{}, nil)
	var ifs struct {
		Interfaces any `json:"interfaces"`
	}
	admin.expect(http.StatusOK, "GET", device+"/capture/interfaces", nil, &ifs)
	if ifs.Interfaces != nil {
		t.Fatalf("an interface list nobody reported: %v", ifs.Interfaces)
	}
	// Bad input is refused with a reason.
	wantStatus(t, admin.do("POST", device+"/captures", map[string]any{"interfaceId": "-w", "durationSeconds": 60, "maxBytes": 4 << 20}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("POST", device+"/captures", map[string]any{"interfaceId": "eth0", "durationSeconds": 7200}), http.StatusUnprocessableEntity, "validation_failed")

	var cap struct {
		ID    string `json:"id"`
		State string `json:"state"`
	}
	admin.expect(http.StatusAccepted, "POST", device+"/captures", body, &cap)
	if cap.State != "running" {
		t.Fatalf("%+v", cap)
	}
	wantStatus(t, admin.do("POST", device+"/captures", body), http.StatusConflict, "capture_active")

	// The agent: a stand-in tcpdump that writes the fixture, run by the agent's own code.
	sample, err := filepath.Abs("../capture/testdata/sample.pcap")
	if err != nil {
		t.Fatal(err)
	}
	fake := filepath.Join(t.TempDir(), "tcpdump")
	script := "#!/bin/sh\nwhile [ $# -gt 0 ]; do case \"$1\" in -w) f=\"$2\"; shift;; esac; shift; done\ntrap 'echo \"8 packets captured\" >&2; exit 0' INT TERM\ncp '" + sample + "' \"$f\"\nwhile true; do sleep 0.1; done\n"
	if err := os.WriteFile(fake, []byte(script), 0o700); err != nil { //nolint:gosec // a test script
		t.Fatal(err)
	}
	m := &capture.Manager{Dir: filepath.Join(t.TempDir(), "capture"), Server: clientServer{ac}, GOOS: "linux", Tcpdump: fake,
		PollEvery: 100 * time.Millisecond, StopGrace: 2 * time.Second, RetryDelay: 10 * time.Millisecond}
	var line string
	finished := make(chan struct{})
	params := agentproto.CaptureRunParams{CaptureID: cap.ID, Interface: "eth0", Host: "93.184.216.34", Protocol: "tcp", DurationSeconds: 60, MaxBytes: 4 << 20}
	go func() { line = m.Run(ctx, params); close(finished) }()
	time.Sleep(600 * time.Millisecond)
	admin.expect(http.StatusOK, "POST", "/api/v1/captures/"+cap.ID+"/stop", map[string]any{}, nil)
	select {
	case <-finished:
	case <-time.After(30 * time.Second):
		t.Fatal("the agent did not finish")
	}
	if !strings.Contains(line, `"ok":true`) {
		t.Fatalf("the agent said %s", line)
	}
	var got struct {
		State     string `json:"state"`
		Packets   int    `json:"packets"`
		SizeBytes int64  `json:"sizeBytes"`
		EndedBy   string `json:"endedBy"`
		Filter    string `json:"filter"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/captures/"+cap.ID, nil, &got)
	if got.State != "ready" || got.Packets != 8 || got.EndedBy != "stopped" || got.SizeBytes != 771 || got.Filter != "host 93.184.216.34 and tcp" {
		t.Fatalf("%+v", got)
	}
	var list struct {
		Captures []struct{ ID string } `json:"captures"`
	}
	admin.expect(http.StatusOK, "GET", device+"/captures", nil, &list)
	if len(list.Captures) != 1 {
		t.Fatalf("%+v", list)
	}

	// Download, with the step-up and the audit record.
	r := admin.do("GET", "/api/v1/captures/"+cap.ID+"/download", nil)
	if r.status != http.StatusOK {
		t.Fatalf("download: %d %s", r.status, r.body)
	}
	want, _ := os.ReadFile(sample)
	if !bytes.Equal(r.body, want) {
		t.Fatal("the downloaded file differs from the capture")
	}
	wantStatus(t, tech.do("GET", "/api/v1/captures/"+cap.ID+"/download", nil), http.StatusUnauthorized, "step_up_required")
	wantStatus(t, tech.do("DELETE", "/api/v1/captures/"+cap.ID, nil), http.StatusUnauthorized, "step_up_required")

	// The viewer: with no sharkd running the console says so; with one, it opens the capture.
	wantStatus(t, admin.do("POST", "/api/v1/captures/"+cap.ID+"/open", map[string]any{}), http.StatusServiceUnavailable, "viewer_unavailable")
	if bin, err := osexec.LookPath("sharkd"); err == nil {
		dir := h.deps.Capture.Dir()
		_ = os.Chmod(dir, 0o755)                                        //nolint:gosec // sharkd, running as another user in CI, reads the folder
		_ = os.Chmod(filepath.Join(dir, cap.ID+".cap"), 0o644)          //nolint:gosec // as above
		_ = os.Chmod(h.dataDir, 0o755)                                  //nolint:gosec // as above
		sock := filepath.Join(h.dataDir, "pcapview-run", "sharkd.sock") // the app made the folder
		cmd := osexec.Command(bin, "unix:"+sock)                        //nolint:gosec // sharkd from the PATH, in a test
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
		h.deps.Viewer.Prefix = dir
		var opened struct {
			Status struct {
				Frames  int      `json:"frames"`
				Columns []string `json:"columns"`
			} `json:"status"`
		}
		admin.expect(http.StatusOK, "POST", "/api/v1/captures/"+cap.ID+"/open", map[string]any{}, &opened)
		if opened.Status.Frames != 8 {
			t.Fatalf("%+v", opened)
		}
		var rows struct {
			Result []struct {
				C []string `json:"c"`
			} `json:"result"`
		}
		admin.expect(http.StatusOK, "POST", "/api/v1/captures/"+cap.ID+"/rpc", map[string]any{"method": "frames", "params": map[string]any{"filter": "http"}}, &rows)
		if len(rows.Result) != 2 || rows.Result[0].C[4] != "HTTP" {
			t.Fatalf("%+v", rows)
		}
		var frame struct {
			Result struct {
				Bytes string `json:"bytes"`
			} `json:"result"`
		}
		admin.expect(http.StatusOK, "POST", "/api/v1/captures/"+cap.ID+"/rpc", map[string]any{"method": "frame", "params": map[string]any{"frame": 6}}, &frame)
		if frame.Result.Bytes == "" {
			t.Fatal("no bytes for a frame")
		}
		wantStatus(t, admin.do("POST", "/api/v1/captures/"+cap.ID+"/rpc", map[string]any{"method": "check", "params": map[string]any{"filter": "tcp.port=="}}), http.StatusUnprocessableEntity, "viewer_error")
		admin.expect(http.StatusNoContent, "POST", "/api/v1/captures/"+cap.ID+"/close", map[string]any{}, nil)
	}
	// Anything but the allowed requests is refused, and a technician cannot reach the relay.
	wantStatus(t, admin.do("POST", "/api/v1/captures/"+cap.ID+"/rpc", map[string]any{"method": "load", "params": map[string]any{"file": "/etc/passwd"}}), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, tech.do("POST", "/api/v1/captures/"+cap.ID+"/rpc", map[string]any{"method": "status"}), http.StatusUnauthorized, "step_up_required")

	// Delete: the row and the file go; the audit log keeps who did what.
	admin.expect(http.StatusNoContent, "DELETE", "/api/v1/captures/"+cap.ID, nil, nil)
	wantStatus(t, admin.do("GET", "/api/v1/captures/"+cap.ID, nil), http.StatusNotFound, "")
	if _, err := os.Stat(filepath.Join(h.deps.Capture.Dir(), cap.ID+".cap")); !os.IsNotExist(err) {
		t.Fatal("the file is still on the server")
	}
	var entries struct {
		Items []struct {
			Action string `json:"action"`
		} `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/audit?limit=200", nil, &entries)
	seen := map[string]bool{}
	for _, e := range entries.Items {
		seen[e.Action] = true
	}
	for _, a := range []string{"capture.start", "capture.stop", "capture.finished", "capture.download", "capture.delete"} {
		if !seen[a] {
			t.Errorf("no audit record %s (have %v)", a, seen)
		}
	}
}

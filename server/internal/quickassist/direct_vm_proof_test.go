//go:build integration && vmproof

package quickassist_test

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"image"
	"image/draw"
	"image/jpeg"
	"image/png"
	"io"
	"log/slog"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentapi"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi/quickassistapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	qa "github.com/paulmataruso/easyrmm/server/internal/quickassist"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// Proof on the Win11 VM: a real Windows runner, in an interactive desktop
// session (an RDP session shown on DISPLAY), against this server. Not part of
// CI (build tag vmproof); the environment names the machines:
//
//	QAVM_HOST=172.16.0.62 QAVM_ME=172.16.0.45 QAVM_OUT=<dir for the pictures> DISPLAY=:99 XAUTHORITY=...
func TestDirectOnTheVM(t *testing.T) {
	host, me, outDir := os.Getenv("QAVM_HOST"), os.Getenv("QAVM_ME"), os.Getenv("QAVM_OUT")
	if host == "" || me == "" || outDir == "" {
		t.Skip("QAVM_HOST, QAVM_ME and QAVM_OUT are not set")
	}
	ssh := func(cmd string) string {
		out, _ := exec.Command("sshpass", "-p", "test", "ssh", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-q", "test@"+host, cmd).CombinedOutput()
		return string(out)
	}
	scp := func(local, remote string) {
		if out, err := exec.Command("sshpass", "-p", "test", "scp", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-q", local, "test@"+host+":"+remote).CombinedOutput(); err != nil {
			t.Fatalf("scp: %v %s", err, out)
		}
	}
	const rdir = `C:\Users\test\AppData\Local\Temp\qad-direct`
	const rdirSlash = "C:/Users/test/AppData/Local/Temp/qad-direct"

	// The server, reachable from the VM.
	inst := testdb.New(t)
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	ln, err := net.Listen("tcp", me+":0")
	if err != nil {
		t.Fatal(err)
	}
	pub := "https://" + ln.Addr().String()
	caPEM, cert := selfSigned(t, me)
	var handler http.Handler
	var hmu sync.Mutex
	srv := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hmu.Lock()
		h := handler
		hmu.Unlock()
		h.ServeHTTP(w, r)
	}))
	srv.Listener = ln
	srv.TLS = &tls.Config{Certificates: []tls.Certificate{cert}}
	srv.StartTLS()
	t.Cleanup(srv.Close)
	f := &fx{t: t, ctx: context.Background(), db: inst.DB, svc: qa.New(inst.DB, audit.New(inst.DB, nil), key, pub)}
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)

	dir := t.TempDir()
	bin := filepath.Join(dir, "easyrmm-agent-windows-amd64.exe")
	build := exec.Command("go", "build", "-o", bin, "github.com/paulmataruso/easyrmm/agent/cmd/easyrmm-agent")
	build.Env = append(os.Environ(), "CGO_ENABLED=0", "GOOS=windows", "GOARCH=amd64")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("building the agent: %v\n%s", err, out)
	}
	builds, err := agents.LoadBuilds(dir)
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	asvc := agents.New(inst.DB, audit.New(inst.DB, time.Now), nil, log)
	asvc.SetKeys(jobkeys.Static(key))
	api, err := agentapi.New(asvc, builds, []agentapi.Address{{URL: pub}}, nil, log)
	if err != nil {
		t.Fatal(err)
	}
	api.WithQuickAssist(f.svc)
	tech := f.user(rbac.RoleTechnician, f.acme)
	mux := http.NewServeMux()
	mux.Handle("/api/agent/", api.Handler())
	quickassistapi.New(f.svc, stepUpNever{}, builds).Register(mux)
	mux.HandleFunc("GET /viewer/{id}", func(w http.ResponseWriter, r *http.Request) {
		_ = f.svc.ViewerStream(w, r, tech, uuid.MustParse(r.PathValue("id")))
	})
	hmu.Lock()
	handler = mux
	hmu.Unlock()

	direct := qa.EngineDirect
	if _, err := f.svc.SetEngineDefaults(f.ctx, access.System("test"), qa.EngineDefaultsPatch{Windows: &direct}); err != nil {
		t.Fatal(err)
	}

	// The runner as the user gets it, put on the VM and started in its desktop.
	link := f.oneTime(tech, f.acme)
	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(caPEM)
	hc := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{RootCAs: pool}}}
	resp, err := hc.Get(pub + "/qa/" + link.Token + "/download?os=windows")
	if err != nil || resp.StatusCode != 200 {
		t.Fatalf("download: %v %v", resp, err)
	}
	exe := filepath.Join(dir, "qa.exe")
	b, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if err := os.WriteFile(exe, b, 0o700); err != nil {
		t.Fatal(err)
	}
	ssh(`taskkill /f /im qa.exe & ping -n 3 127.0.0.1 >nul & cmd /c rmdir /s /q ` + rdir + `\qabase & del /q ` + rdir + `\qa.exe ` + rdir + `\out2.txt`)
	scp(exe, rdirSlash+"/qa.exe")
	if err := os.WriteFile(filepath.Join(dir, "ca.pem"), caPEM, 0o600); err != nil {
		t.Fatal(err)
	}
	scp(filepath.Join(dir, "ca.pem"), rdirSlash+"/ca.pem")
	cmd := "cd /d " + rdir + "\r\nqa.exe quick-assist --elevated --ca-file " + rdir + "\\ca.pem --server " + pub + " --base-dir " + rdir + "\\qabase --poll 200ms > out2.txt 2>&1\r\n"
	if err := os.WriteFile(filepath.Join(dir, "run-qa.cmd"), []byte(cmd), 0o600); err != nil {
		t.Fatal(err)
	}
	scp(filepath.Join(dir, "run-qa.cmd"), rdirSlash+"/run-qa.cmd")
	x := func(args ...string) {
		if out, err := exec.Command("xdotool", args...).CombinedOutput(); err != nil {
			t.Fatalf("xdotool %v: %v %s", args, err, out)
		}
	}
	x("key", "super+r")
	time.Sleep(2 * time.Second)
	x("type", "--delay", "60", `cmd /c `+rdir+`\run-qa.cmd`)
	x("key", "Return")

	// The code the user would read out.
	var code string
	deadline := time.Now().Add(60 * time.Second)
	for code == "" && time.Now().Before(deadline) {
		if m := regexp.MustCompile(`Your session code: (\d{6})`).FindStringSubmatch(ssh(`type ` + rdir + `\out2.txt`)); m != nil {
			code = m[1]
		}
		time.Sleep(500 * time.Millisecond)
	}
	if code == "" {
		t.Fatalf("no code. runner says:\n%s", ssh(`type `+rdir+`\out2.txt`))
	}
	var sid uuid.UUID
	for i := 0; sid == uuid.Nil && time.Now().Before(deadline); i++ {
		if i%8 == 0 {
			x("key", "alt+y") // Allow, on the consent window
		}
		list, _ := f.svc.ListSessions(f.ctx, tech, f.acme, []string{qa.SessionRequested})
		if len(list) == 1 {
			sid = list[0].ID
		}
		time.Sleep(250 * time.Millisecond)
	}
	if sid == uuid.Nil {
		t.Fatalf("no request. runner says:\n%s", ssh(`type `+rdir+`\out2.txt`))
	}
	t.Logf("runner is waiting; code %s", code)
	time.Sleep(3 * time.Second) // the runner prepares its engine while it waits

	// The technician accepts and the console opens the screen at once.
	t0 := time.Now()
	if _, err := f.svc.Accept(f.ctx, tech, sid, code); err != nil {
		t.Fatal(err)
	}
	wsURL := "ws" + strings.TrimPrefix(pub, "http") + "/viewer/" + sid.String()
	dctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(dctx, wsURL, &websocket.DialOptions{Subprotocols: []string{qadirect.Subprotocol}, HTTPClient: hc})
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ws.CloseNow() }()
	ws.SetReadLimit(qadirect.MaxFrame + 64)
	var canvas *image.RGBA
	var hello qadirect.Hello
	frames, bytesIn := 0, 0
	var first time.Duration
	var mu sync.Mutex
	go func() {
		for {
			_, msg, err := ws.Read(context.Background())
			if err != nil {
				return
			}
			mu.Lock()
			bytesIn += len(msg)
			switch msg[0] {
			case qadirect.TypeHello:
				_ = json.Unmarshal(msg[1:], &hello)
				canvas = image.NewRGBA(image.Rect(0, 0, hello.Monitors[0].W, hello.Monitors[0].H))
			case qadirect.TypeControl:
				t.Logf("control: %s", msg[1:])
			case qadirect.TypeFrame:
				fr, err := qadirect.DecodeFrame(msg)
				if err == nil && canvas != nil {
					if pic, err := jpeg.Decode(bytes.NewReader(fr.Data)); err == nil {
						draw.Draw(canvas, image.Rect(int(fr.X), int(fr.Y), int(fr.X)+int(fr.W), int(fr.Y)+int(fr.H)), pic, image.Point{}, draw.Src)
						if frames == 0 {
							first = time.Since(t0)
						}
						frames++
					}
				}
			}
			mu.Unlock()
		}
	}()
	pump := func(d time.Duration) { time.Sleep(d) }
	pump(6 * time.Second)
	mu.Lock()
	nf := frames
	mu.Unlock()
	if nf == 0 {
		t.Fatalf("no picture. runner says:\n%s", ssh(`type `+rdir+`\out2.txt`))
	}
	mu.Lock()
	t.Logf("FIRST FRAME %v after the accept (viewer dialled right after it); %d frames, %d bytes, screen %dx%d", first, frames, bytesIn, hello.Monitors[0].W, hello.Monitors[0].H)
	mu.Unlock()
	save := func(name string) {
		fh, err := os.Create(filepath.Join(outDir, name))
		if err != nil {
			t.Fatal(err)
		}
		defer func() { _ = fh.Close() }()
		mu.Lock()
		defer mu.Unlock()
		if err := png.Encode(fh, canvas); err != nil {
			t.Fatal(err)
		}
	}
	save("before.png")

	// Input: a click on the Start button, then a key.
	pointer := func(typ string, x, y int) {
		b, _ := json.Marshal(qadirect.Input{Type: typ, X: x, Y: y})
		if err := ws.Write(context.Background(), websocket.MessageBinary, append([]byte{qadirect.TypeInput}, b...)); err != nil {
			t.Fatal(err)
		}
	}
	sx, sy := 418, 776
	pointer("mv", sx-30, sy-30)
	time.Sleep(100 * time.Millisecond)
	pointer("mv", sx, sy)
	time.Sleep(100 * time.Millisecond)
	pointer("md", sx, sy)
	time.Sleep(60 * time.Millisecond)
	pointer("mu", sx, sy)
	sendKey := func(code string, down bool) {
		typ := "ku"
		if down {
			typ = "kd"
		}
		b, _ := json.Marshal(qadirect.Input{Type: typ, Code: code})
		if err := ws.Write(context.Background(), websocket.MessageBinary, append([]byte{qadirect.TypeInput}, b...)); err != nil {
			t.Fatal(err)
		}
	}
	time.Sleep(1500 * time.Millisecond)
	for _, c := range []string{"KeyN", "KeyO", "KeyT", "KeyE", "KeyP", "KeyA", "KeyD"} {
		sendKey(c, true)
		time.Sleep(30 * time.Millisecond)
		sendKey(c, false)
		time.Sleep(30 * time.Millisecond)
	}
	mu.Lock()
	frames = 0
	mu.Unlock()
	pump(4 * time.Second)
	mu.Lock()
	t.Logf("after typing: %d frames", frames)
	mu.Unlock()
	save("after.png")

	// End: the runner reports a verified cleanup.
	if err := f.svc.End(f.ctx, tech, sid); err != nil {
		t.Fatal(err)
	}
	time.Sleep(6 * time.Second)
	out := ssh(`type ` + rdir + `\out2.txt`)
	t.Logf("runner output:\n%s", out)
	if n := f.count(`SELECT count(*) FROM quick_assist_sessions WHERE id = $1 AND cleanup = 'verified'`, sid); n != 1 {
		t.Errorf("cleanup not verified")
	}
	steps, _ := f.svc.ListSessions(f.ctx, tech, f.acme, []string{qa.SessionEnded})
	if len(steps) == 1 {
		s := steps[0].Steps
		t.Logf("server-side steps: accepted->runnerTold %v, ->directStarted %v, ->directFirstFrame %v (engine %s)",
			s[qa.StepRunnerTold].Sub(s[qa.StepAccepted]), s[qa.StepDirectStarted].Sub(s[qa.StepAccepted]), s[qa.StepDirectFirstFrame].Sub(s[qa.StepAccepted]), steps[0].Engine)
	}
	fmt.Println("ok")
}

// selfSigned is a certificate for the address, which is also its own CA.
func selfSigned(t *testing.T, ip string) ([]byte, tls.Certificate) {
	t.Helper()
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	tpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "qa proof"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(24 * time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IsCA: true, BasicConstraintsValid: true, IPAddresses: []net.IP{net.ParseIP(ip)},
	}
	der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, &k.PublicKey, k)
	if err != nil {
		t.Fatal(err)
	}
	pemCert := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	return pemCert, tls.Certificate{Certificate: [][]byte{der}, PrivateKey: k}
}

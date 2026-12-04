//go:build integration && vmproof

package quickassist_test

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"image"
	"image/color"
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
	"strconv"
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
// session (an RDP session shown on DISPLAY, which also gives the keys the user
// presses), against this server. Not part of CI (build tag vmproof); the
// environment names the machines:
//
//	QAVM_HOST=172.16.0.62 QAVM_ME=172.16.0.45 QAVM_OUT=<dir for the pictures and numbers> DISPLAY=:98
//
// Everything is done from a temp folder on the VM and removed afterwards; the
// installed agent is never touched.

const (
	vmDir      = `C:\Users\test\AppData\Local\Temp\qad-direct`
	vmDirSlash = "C:/Users/test/AppData/Local/Temp/qad-direct"
)

// vmSession is one Quick Assist session with the real runner on the VM, and
// the technician's end of its Direct stream.
type vmSession struct {
	t      *testing.T
	f      *fx
	tech   access.Caller
	sid    uuid.UUID
	ws     *websocket.Conn
	out    string
	ssh    func(string) string
	accept time.Time

	mu       sync.Mutex
	canvas   *image.RGBA
	hello    qadirect.Hello
	frames   int
	bytes    int
	first    time.Duration
	controls []qadirect.Control
	cursors  []string
	clips    []string
	acks     []qadirect.FileStatus
	closed   string
}

func vmEnvVars(t *testing.T) (host, me, outDir string) {
	host, me, outDir = os.Getenv("QAVM_HOST"), os.Getenv("QAVM_ME"), os.Getenv("QAVM_OUT")
	if host == "" || me == "" || outDir == "" {
		t.Skip("QAVM_HOST, QAVM_ME and QAVM_OUT are not set")
	}
	return host, me, outDir
}

// startVMSession brings up the server, puts the runner on the VM, starts it in
// the user's desktop, clicks Allow, accepts as the technician and attaches the
// viewer. engine is the engine the server chooses.
func startVMSession(t *testing.T, engine string) *vmSession {
	host, me, outDir := vmEnvVars(t)
	s := &vmSession{t: t, out: outDir}
	s.ssh = func(cmd string) string {
		out, _ := exec.Command("sshpass", "-p", "test", "ssh", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-q", "test@"+host, cmd).CombinedOutput()
		return string(out)
	}
	scp := func(local, remote string) {
		if out, err := exec.Command("sshpass", "-p", "test", "scp", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-q", local, "test@"+host+":"+remote).CombinedOutput(); err != nil {
			t.Fatalf("scp: %v %s", err, out)
		}
	}
	// What is left of an earlier run goes first; the installed agent is not named here.
	s.ssh(`schtasks /delete /tn qadproof /f & taskkill /f /im qa.exe & ping -n 3 127.0.0.1 >nul & cmd /c rmdir /s /q ` + vmDir + `\qabase & del /q ` + vmDir + `\qa.exe ` + vmDir + `\out2.txt`)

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
	s.f = f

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
	s.tech = f.user(rbac.RoleTechnician, f.acme)
	mux := http.NewServeMux()
	mux.Handle("/api/agent/", api.Handler())
	quickassistapi.New(f.svc, stepUpNever{}, builds).Register(mux)
	mux.HandleFunc("GET /viewer/{id}", func(w http.ResponseWriter, r *http.Request) {
		_ = f.svc.ViewerStream(w, r, s.tech, uuid.MustParse(r.PathValue("id")))
	})
	hmu.Lock()
	handler = mux
	hmu.Unlock()
	if _, err := f.svc.SetEngineDefaults(f.ctx, access.System("test"), qa.EngineDefaultsPatch{Windows: &engine}); err != nil {
		t.Fatal(err)
	}

	// The runner as the user gets it, put on the VM and started in the
	// interactive desktop with a task that runs only while the user is on.
	link := f.oneTime(s.tech, f.acme)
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
	s.ssh(`cmd /c mkdir ` + vmDir + ` & cmd /c rmdir /s /q "C:\Users\test\Downloads\EasyRMM Quick Assist"`)
	scp(exe, vmDirSlash+"/qa.exe")
	if err := os.WriteFile(filepath.Join(dir, "ca.pem"), caPEM, 0o600); err != nil {
		t.Fatal(err)
	}
	scp(filepath.Join(dir, "ca.pem"), vmDirSlash+"/ca.pem")
	cmd := "cd /d " + vmDir + "\r\nqa.exe quick-assist --elevated --ca-file " + vmDir + "\\ca.pem --server " + pub + " --base-dir " + vmDir + "\\qabase > out2.txt 2>&1\r\n"
	if err := os.WriteFile(filepath.Join(dir, "run-qa.cmd"), []byte(cmd), 0o600); err != nil {
		t.Fatal(err)
	}
	scp(filepath.Join(dir, "run-qa.cmd"), vmDirSlash+"/run-qa.cmd")
	t.Cleanup(func() {
		s.ssh(`schtasks /delete /tn qadproof /f & taskkill /f /im qa.exe`)
	})
	s.ssh(`schtasks /create /tn qadproof /tr "cmd /c ` + vmDir + `\run-qa.cmd" /sc once /st 23:59 /ru test /it /f`)
	s.ssh(`schtasks /run /tn qadproof`)

	// The code the user would read out.
	var code string
	deadline := time.Now().Add(60 * time.Second)
	for code == "" && time.Now().Before(deadline) {
		if m := regexp.MustCompile(`Your session code: (\d{6})`).FindStringSubmatch(s.ssh(`type ` + vmDir + `\out2.txt`)); m != nil {
			code = m[1]
		}
		time.Sleep(500 * time.Millisecond)
	}
	if code == "" {
		t.Fatalf("no code. runner says:\n%s", s.ssh(`type `+vmDir+`\out2.txt`))
	}
	for i := 0; s.sid == uuid.Nil && time.Now().Before(deadline); i++ {
		if i%8 == 0 {
			xdo(t, "key", "alt+y") // Allow, on the consent window
		}
		list, _ := f.svc.ListSessions(f.ctx, s.tech, f.acme, []string{qa.SessionRequested})
		if len(list) == 1 {
			s.sid = list[0].ID
		}
		time.Sleep(250 * time.Millisecond)
	}
	if s.sid == uuid.Nil {
		t.Fatalf("no request. runner says:\n%s", s.ssh(`type `+vmDir+`\out2.txt`))
	}
	t.Logf("runner is waiting; code %s", code)
	time.Sleep(3 * time.Second) // the runner prepares its engine while it waits

	s.accept = time.Now()
	if _, err := f.svc.Accept(f.ctx, s.tech, s.sid, code); err != nil {
		t.Fatal(err)
	}
	if engine != qa.EngineDirect {
		return s
	}
	wsURL := "ws" + strings.TrimPrefix(pub, "http") + "/viewer/" + s.sid.String()
	dctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(dctx, wsURL, &websocket.DialOptions{Subprotocols: []string{qadirect.Subprotocol}, HTTPClient: hc})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ws.CloseNow() })
	ws.SetReadLimit(qadirect.MaxFrame + 64)
	s.ws = ws
	go s.read()
	return s
}

func xdo(t *testing.T, args ...string) {
	t.Helper()
	if out, err := exec.Command("xdotool", args...).CombinedOutput(); err != nil {
		t.Fatalf("xdotool %v: %v %s", args, err, out)
	}
}

// read keeps the technician's picture and everything else the runner says.
func (s *vmSession) read() {
	for {
		_, msg, err := s.ws.Read(context.Background())
		if err != nil {
			s.mu.Lock()
			s.closed = websocket.CloseStatus(err).String() + " " + err.Error()
			s.mu.Unlock()
			return
		}
		s.mu.Lock()
		s.bytes += len(msg)
		switch msg[0] {
		case qadirect.TypeHello:
			_ = json.Unmarshal(msg[1:], &s.hello)
			s.canvas = image.NewRGBA(image.Rect(0, 0, s.hello.Monitors[0].W, s.hello.Monitors[0].H))
		case qadirect.TypeControl:
			var c qadirect.Control
			_ = json.Unmarshal(msg[1:], &c)
			s.controls = append(s.controls, c)
		case qadirect.TypeCursor:
			var c qadirect.Cursor
			_ = json.Unmarshal(msg[1:], &c)
			s.cursors = append(s.cursors, c.Shape)
		case qadirect.TypeClip:
			s.clips = append(s.clips, string(msg[1:]))
		case qadirect.TypeFileAck:
			var a qadirect.FileStatus
			_ = json.Unmarshal(msg[1:], &a)
			s.acks = append(s.acks, a)
		case qadirect.TypeFrame:
			if fr, err := qadirect.DecodeFrame(msg); err == nil && s.canvas != nil && fr.Monitor == 0 {
				if pic, err := jpeg.Decode(bytes.NewReader(fr.Data)); err == nil {
					draw.Draw(s.canvas, image.Rect(int(fr.X), int(fr.Y), int(fr.X)+int(fr.W), int(fr.Y)+int(fr.H)), pic, image.Point{}, draw.Src)
					if s.frames == 0 {
						s.first = time.Since(s.accept)
					}
					s.frames++
				}
			}
		}
		s.mu.Unlock()
	}
}

func (s *vmSession) wait(what string, d time.Duration, ok func() bool) {
	s.t.Helper()
	deadline := time.Now().Add(d)
	for {
		s.mu.Lock()
		good := ok()
		s.mu.Unlock()
		if good {
			return
		}
		if time.Now().After(deadline) {
			s.t.Fatalf("timed out waiting for %s. runner says:\n%s", what, s.ssh(`type `+vmDir+`\out2.txt`))
		}
		time.Sleep(100 * time.Millisecond)
	}
}

func (s *vmSession) sendJSON(typ byte, v any) {
	s.t.Helper()
	b, _ := json.Marshal(v)
	s.sendRaw(append([]byte{typ}, b...))
}

func (s *vmSession) sendRaw(m []byte) {
	s.t.Helper()
	if err := s.ws.Write(context.Background(), websocket.MessageBinary, m); err != nil {
		s.t.Fatal(err)
	}
}

func (s *vmSession) ptr(typ string, x, y int) {
	s.sendJSON(qadirect.TypeInput, qadirect.Input{Type: typ, X: x, Y: y})
}

func (s *vmSession) click(x, y int) {
	s.ptr("mv", x, y)
	time.Sleep(80 * time.Millisecond)
	s.ptr("md", x, y)
	time.Sleep(50 * time.Millisecond)
	s.ptr("mu", x, y)
}

func (s *vmSession) key(code string) {
	s.sendJSON(qadirect.TypeInput, qadirect.Input{Type: "kd", Code: code})
	time.Sleep(30 * time.Millisecond)
	s.sendJSON(qadirect.TypeInput, qadirect.Input{Type: "ku", Code: code})
	time.Sleep(30 * time.Millisecond)
}

func (s *vmSession) save(name string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	fh, err := os.Create(filepath.Join(s.out, name))
	if err != nil {
		s.t.Fatal(err)
	}
	defer func() { _ = fh.Close() }()
	if err := png.Encode(fh, s.canvas); err != nil {
		s.t.Fatal(err)
	}
}

func (s *vmSession) at(x, y int) color.RGBA {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.canvas.RGBAAt(x, y)
}

func near(c color.RGBA, r, g, b uint8) bool {
	d := func(a, b uint8) int {
		if a > b {
			return int(a - b)
		}
		return int(b - a)
	}
	return d(c.R, r) < 70 && d(c.G, g) < 70 && d(c.B, b) < 70
}

// uiForm is a window of the proof's own, run in the user's desktop: a text box
// (the text cursor), a button (the hand), a box that writes down what is typed
// into it, and a moving picture for the soak. It is removed afterwards.
const uiForm = `Add-Type -AssemblyName System.Windows.Forms, System.Drawing
$f = New-Object Windows.Forms.Form
$f.Text = 'qad proof'; $f.StartPosition = 'Manual'; $f.Location = '40,60'; $f.ClientSize = '640,420'; $f.TopMost = $true
$t = New-Object Windows.Forms.TextBox; $t.Location = '20,20'; $t.Size = '300,28'; $t.Font = 'Segoe UI,12'
$b = New-Object Windows.Forms.Button; $b.Text = 'hand'; $b.Location = '340,18'; $b.Size = '100,32'; Add-Type -MemberDefinition '[DllImport("user32.dll")] public static extern IntPtr LoadCursor(IntPtr h, int id);' -Name NativeCur -Namespace Q
$b.Cursor = New-Object Windows.Forms.Cursor([Q.NativeCur]::LoadCursor([IntPtr]::Zero, 32649))
$clicks = 0; $b.Add_Click({ $script:clicks++ })
$p = New-Object Windows.Forms.PictureBox; $p.Location = '20,70'; $p.Size = '600,320'; $p.BackColor = 'Black'
$f.Controls.AddRange(@($t, $b, $p))
$n = 0
$tm = New-Object Windows.Forms.Timer; $tm.Interval = 100
$tm.Add_Tick({
  $script:n++
  $bmp = New-Object Drawing.Bitmap 600, 320
  $g = [Drawing.Graphics]::FromImage($bmp)
  $x = ($script:n * 12) % 540
  $g.FillRectangle([Drawing.Brushes]::OrangeRed, $x, 40, 60, 60)
  $g.FillEllipse([Drawing.Brushes]::DeepSkyBlue, 540 - $x, 160, 50, 50)
  $g.DrawString("frame $($script:n)", (New-Object Drawing.Font 'Consolas', 16), [Drawing.Brushes]::White, 10, 280)
  $g.Dispose(); $old = $p.Image; $p.Image = $bmp; if ($old) { $old.Dispose() }
  $cur = $t.Text + '|' + $script:clicks
  if ($cur -ne $script:last) { $script:last = $cur; Set-Content -Path '__FORMFILE__' -Value $cur -Encoding UTF8 }
})
$tm.Start()
$f.Add_Shown({ $f.Activate() })
[Windows.Forms.Application]::Run($f)
`

// killForm stops the proof's own window, by its script's name only; other
// PowerShell windows on the machine are not touched.
const killForm = `Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*qad-direct*form.ps1*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
`

// startUI runs the form in the user's desktop and returns where the screen it
// is on puts its text box and button (the form is at 40,60 in physical
// pixels at 100 %, scaled by the screen's scaling otherwise).
func (s *vmSession) startUI() {
	s.t.Helper()
	script := strings.ReplaceAll(uiForm, "__FORMFILE__", vmDir+`\form.txt`)
	local := filepath.Join(s.t.TempDir(), "form.ps1")
	if err := os.WriteFile(local, []byte(script), 0o600); err != nil {
		s.t.Fatal(err)
	}
	if out, err := exec.Command("sshpass", "-p", "test", "scp", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-q", local, "test@"+os.Getenv("QAVM_HOST")+":"+vmDirSlash+"/form.ps1").CombinedOutput(); err != nil {
		s.t.Fatalf("scp: %v %s", err, out)
	}
	s.ssh(`schtasks /create /tn qadform /tr "powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Normal -File ` + vmDir + `\form.ps1" /sc once /st 23:59 /ru test /it /f & schtasks /run /tn qadform`)
	kill := filepath.Join(s.t.TempDir(), "killform.ps1")
	if err := os.WriteFile(kill, []byte(killForm), 0o600); err != nil {
		s.t.Fatal(err)
	}
	if out, err := exec.Command("sshpass", "-p", "test", "scp", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-q", kill, "test@"+os.Getenv("QAVM_HOST")+":"+vmDirSlash+"/killform.ps1").CombinedOutput(); err != nil {
		s.t.Fatalf("scp: %v %s", err, out)
	}
	s.t.Cleanup(func() {
		s.ssh(`schtasks /delete /tn qadform /f & powershell -NoProfile -ExecutionPolicy Bypass -File ` + vmDir + `\killform.ps1`)
	})
}

func (s *vmSession) formText() string {
	for range 10 {
		out := strings.TrimSpace(strings.TrimPrefix(s.ssh(`type `+vmDir+`\form.txt`), "\ufeff"))
		// The form writes the file now and then; a read at that moment fails, so it is read again.
		if !strings.Contains(out, "cannot access") && !strings.Contains(out, "cannot find") {
			return out
		}
		time.Sleep(300 * time.Millisecond)
	}
	return ""
}

func sha(b []byte) string { h := sha256.Sum256(b); return hex.EncodeToString(h[:]) }

// TestDirectOnTheVM is the proof of the whole Direct engine on a real Windows
// desktop: the picture, the border, the cursor, the clipboard, a file, the
// user's pause, the bar the technician cannot click, and the switch to MeshAgent.
func TestDirectOnTheVM(t *testing.T) {
	s := startVMSession(t, qa.EngineDirect)
	s.wait("the first picture", 40*time.Second, func() bool { return s.frames > 0 })
	s.mu.Lock()
	t.Logf("FIRST FRAME %v after the accept; screen %dx%d scale %d%%; hello clipboard=%v files=%v engines=%v",
		s.first, s.hello.Monitors[0].W, s.hello.Monitors[0].H, s.hello.Monitors[0].Scale, s.hello.Clipboard, s.hello.Files, s.hello.Engines)
	w, h, scale := s.hello.Monitors[0].W, s.hello.Monitors[0].H, max(100, s.hello.Monitors[0].Scale)
	hello := s.hello
	s.mu.Unlock()
	if want := os.Getenv("QAVM_EXPECT_SCALE"); want != "" {
		if n, _ := strconv.Atoi(want); n != scale {
			t.Errorf("the screen's scaling is %d%%, expected %d%%", scale, n)
		}
	}
	if !hello.Clipboard || !hello.Files || len(hello.Engines) != 1 {
		t.Errorf("hello: %+v", hello)
	}

	// The border: a red frame round the screen and the bar at the top.
	time.Sleep(2 * time.Second)
	s.save("border.png")
	if c := s.at(1, 1); !near(c, 200, 30, 30) {
		t.Errorf("no red border at the corner: %v", c)
	}
	if c := s.at(w/2, h-2); !near(c, 200, 30, 30) {
		t.Errorf("no red border at the bottom: %v", c)
	}
	barY, barX0 := 10*scale/100, (w-850*scale/100)/2
	if c := s.at(barX0+10, barY); !near(c, 150, 20, 20) {
		t.Errorf("no bar at the top: %v", c)
	}
	s.mu.Lock()
	last := s.controls[len(s.controls)-1]
	s.mu.Unlock()
	if last.Paused || !last.Clipboard || !last.Files {
		t.Errorf("control state: %+v", last)
	}

	s.startUI()
	// Physical pixels of the form's text box and button: the form is at 40,60 on screen, its client area a title bar lower.
	s.wait("the form to show", 40*time.Second, func() bool { return s.frames > 5 })
	time.Sleep(6 * time.Second)
	s.save("form.png")
	titleBar := 31 * scale / 100
	ptrTextX, ptrTextY := (40+20+150)*scale/100, 60*scale/100+titleBar+(20+14)*scale/100
	ptrBtnX, ptrBtnY := (40+340+50)*scale/100, 60*scale/100+titleBar+(18+16)*scale/100
	t.Logf("text box at %d,%d, button at %d,%d (physical)", ptrTextX, ptrTextY, ptrBtnX, ptrBtnY)

	// The cursor's shape follows what is under it: the text cursor over the
	// text box, the hand over the button.
	s.ptr("mv", ptrTextX-5, ptrTextY)
	s.ptr("mv", ptrTextX, ptrTextY)
	s.wait("the text cursor", 10*time.Second, func() bool { return contains(s.cursors, "text") })
	s.ptr("mv", ptrBtnX-5, ptrBtnY)
	s.ptr("mv", ptrBtnX, ptrBtnY)
	s.wait("the hand cursor", 10*time.Second, func() bool { return contains(s.cursors, "pointer") })
	s.mu.Lock()
	t.Logf("cursor shapes seen: %v", s.cursors)
	s.mu.Unlock()

	// Mouse and keys: a click on the button counts, typing reaches the text box.
	s.click(ptrBtnX, ptrBtnY)
	s.click(ptrTextX, ptrTextY)
	for _, c := range []string{"KeyO", "KeyK"} {
		s.key(c)
	}
	deadline := time.Now().Add(15 * time.Second)
	for !strings.HasPrefix(s.formText(), "ok|1") && time.Now().Before(deadline) {
		time.Sleep(500 * time.Millisecond)
	}
	if got := s.formText(); got != "ok|1" {
		t.Errorf("the form says %q, want \"ok|1\" (typed ok, one click)", got)
	}

	// The clipboard, both ways: the technician's text is pasted into the text
	// box with Ctrl+V, and read back.
	const sent = "paste-ok é ü 日本"
	s.sendRaw(append([]byte{qadirect.TypeClipSet}, sent...))
	time.Sleep(500 * time.Millisecond)
	s.sendJSON(qadirect.TypeViewer, qadirect.ViewerControl{ClipGet: true})
	s.wait("the clipboard back", 10*time.Second, func() bool { return len(s.clips) > 0 })
	s.mu.Lock()
	if s.clips[len(s.clips)-1] != sent {
		t.Errorf("clipboard read back %q, want %q", s.clips[len(s.clips)-1], sent)
	}
	s.mu.Unlock()
	s.click(ptrTextX, ptrTextY)
	s.sendJSON(qadirect.TypeInput, qadirect.Input{Type: "kd", Code: "ControlLeft"})
	s.key("KeyV")
	s.sendJSON(qadirect.TypeInput, qadirect.Input{Type: "ku", Code: "ControlLeft"})
	deadline = time.Now().Add(15 * time.Second)
	for !strings.Contains(s.formText(), sent) && time.Now().Before(deadline) {
		time.Sleep(500 * time.Millisecond)
	}
	if got := s.formText(); !strings.Contains(got, sent) {
		t.Errorf("the form says %q after Ctrl+V, want it to start with %q", got, sent)
	}

	// A file, through the relay, into Downloads on the computer.
	payload := make([]byte, 300*1024+17)
	_, _ = rand.Read(payload)
	s.sendRaw(qadirect.EncodeFileBegin(qadirect.FileStart{ID: 1, Name: "qad-proof.bin", Size: int64(len(payload))}))
	for off := 0; off < len(payload); off += qadirect.MaxChunk {
		s.sendRaw(qadirect.EncodeFile(qadirect.FileChunk, 1, payload[off:min(len(payload), off+qadirect.MaxChunk)]))
	}
	s.sendRaw(qadirect.EncodeFile(qadirect.FileEnd, 1, nil))
	s.wait("the file's answer", 20*time.Second, func() bool { return len(s.acks) > 0 })
	s.mu.Lock()
	ack := s.acks[0]
	s.mu.Unlock()
	t.Logf("file answer: %+v", ack)
	if ack.State != "saved" {
		t.Fatalf("the file was not saved: %+v", ack)
	}
	hashOut := s.ssh(`certutil -hashfile "` + ack.Path + `" SHA256`)
	if !strings.Contains(strings.ToLower(hashOut), sha(payload)) {
		t.Errorf("the saved file's hash differs: %s", hashOut)
	}
	// A name with a path is refused by the relay, which ends the viewer's stream; so it is the last file test.

	// The user's pause, as the user presses it: nothing is shared until they resume.
	xdo(t, "key", "ctrl+alt+p")
	s.wait("the pause", 10*time.Second, func() bool { return s.controls[len(s.controls)-1].Paused })
	s.mu.Lock()
	f0 := s.frames
	s.mu.Unlock()
	s.ptr("mv", 300, 300) // input while paused is dropped
	s.click(ptrBtnX, ptrBtnY)
	time.Sleep(3 * time.Second)
	s.mu.Lock()
	moved := s.frames - f0
	s.mu.Unlock()
	if moved > 0 {
		t.Errorf("%d pictures arrived while the user had paused", moved)
	}
	if got := s.formText(); !strings.Contains(got, sent) || !strings.HasSuffix(got, "|1") {
		t.Errorf("the technician's click went through while paused: %q", got)
	}
	xdo(t, "key", "ctrl+alt+p")
	s.wait("the resume", 10*time.Second, func() bool { return !s.controls[len(s.controls)-1].Paused })
	s.wait("pictures after the resume", 10*time.Second, func() bool { return s.frames > f0 })

	// The user's switches on the bar are theirs: the technician's click on the
	// clipboard switch changes nothing.
	nControls := func() int { s.mu.Lock(); defer s.mu.Unlock(); return len(s.controls) }
	before := nControls()
	s.click(barX0+(410+170+6+20)*scale/100, barY+8*scale/100)
	time.Sleep(2 * time.Second)
	if got := nControls(); got != before {
		t.Errorf("the technician's click on the user's bar changed something (%d control messages)", got-before)
	}
	// And the user's click on the same switch turns the clipboard off for the technician.
	win := strings.Fields(strings.TrimSpace(xdoOut(t, "search", "--class", "xfreerdp")))
	if len(win) > 0 {
		geo := xdoOut(t, "getwindowgeometry", "--shell", win[0])
		var gx, gy int
		for _, ln := range strings.Split(geo, "\n") {
			if v, ok := strings.CutPrefix(ln, "X="); ok {
				gx, _ = strconv.Atoi(v)
			}
			if v, ok := strings.CutPrefix(ln, "Y="); ok {
				gy, _ = strconv.Atoi(v)
			}
		}
		xdo(t, "mousemove", strconv.Itoa(gx+barX0+(410+170+6+20)*scale/100), strconv.Itoa(gy+barY+8*scale/100), "click", "1")
		s.wait("the clipboard switched off by the user", 10*time.Second, func() bool { return !s.controls[len(s.controls)-1].Clipboard })
		s.sendRaw(append([]byte{qadirect.TypeClipSet}, "must-not-arrive"...))
		s.sendJSON(qadirect.TypeViewer, qadirect.ViewerControl{ClipGet: true})
		time.Sleep(2 * time.Second)
		s.mu.Lock()
		if n := len(s.clips); s.clips[n-1] != sent {
			t.Errorf("the clipboard answered while the user had switched it off: %q", s.clips[n-1])
		}
		s.mu.Unlock()
		xdo(t, "mousemove", strconv.Itoa(gx+barX0+(410+170+6+20)*scale/100), strconv.Itoa(gy+barY+8*scale/100), "click", "1")
		s.wait("the clipboard back on", 10*time.Second, func() bool { return s.controls[len(s.controls)-1].Clipboard })
	} else {
		t.Log("no RDP window found: the user's click on the bar was not tried")
	}
	s.save("after.png")

	// Several screens: this VM has one; what it reports is logged.
	t.Logf("screens reported: %+v", hello.Monitors)

	// The technician asks to try MeshAgent: the runner ends Direct, the server
	// closes the stream with its reason and records the engine change.
	s.sendJSON(qadirect.TypeViewer, qadirect.ViewerControl{Switch: "meshagent"})
	s.wait("the stream to end", 30*time.Second, func() bool { return s.closed != "" })
	s.mu.Lock()
	t.Logf("stream ended: %s", s.closed)
	s.mu.Unlock()
	if !strings.Contains(s.closed, "MeshAgent") {
		t.Errorf("the stream ended with %q", s.closed)
	}
	if n := s.f.count(`SELECT count(*) FROM quick_assist_sessions WHERE id = $1 AND engine = 'meshagent'`, s.sid); n != 1 {
		t.Errorf("the session is not on MeshAgent")
	}
	t.Logf("audit: %v", s.f.actions("quickassist."))

	// End: the runner reports a verified cleanup; the files the proof made are removed.
	if err := s.f.svc.End(s.f.ctx, s.tech, s.sid); err != nil {
		t.Fatal(err)
	}
	cleaned := s.waitCleanup(60 * time.Second)
	out := s.ssh(`type ` + vmDir + `\out2.txt`)
	t.Logf("runner output:\n%s", out)
	if !cleaned {
		t.Errorf("cleanup not verified")
	}
	s.ssh(`cmd /c rmdir /s /q "C:\Users\test\Downloads\EasyRMM Quick Assist"`)
	fmt.Println("ok")
}

// waitCleanup waits for the runner's verified cleanup report, which it sends
// when it next asks the server (every 20 seconds while a session is active).
func (s *vmSession) waitCleanup(d time.Duration) bool {
	deadline := time.Now().Add(d)
	for time.Now().Before(deadline) {
		if s.f.count(`SELECT count(*) FROM quick_assist_sessions WHERE id = $1 AND cleanup = 'verified'`, s.sid) == 1 {
			return true
		}
		time.Sleep(time.Second)
	}
	return false
}

func xdoOut(t *testing.T, args ...string) string {
	t.Helper()
	out, err := exec.Command("xdotool", args...).CombinedOutput()
	if err != nil {
		t.Logf("xdotool %v: %v %s", args, err, out)
	}
	return string(out)
}

func contains(l []string, v string) bool {
	for _, x := range l {
		if x == v {
			return true
		}
	}
	return false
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

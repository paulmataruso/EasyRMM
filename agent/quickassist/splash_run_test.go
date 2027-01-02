package quickassist

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"image"
	"image/color"
	"image/png"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/quickassist/splash"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/qaticket"
)

// fakeQA is a server for the runner: it records what it was asked and, at the
// session's first end message, what the runner's folder held.
type fakeQA struct {
	t       *testing.T
	jobPriv ed25519.PrivateKey
	base    string
	logo    string
	brandOK bool

	mu       sync.Mutex
	state    string
	ends     []map[string]any
	staged   bool // the folder held MeshAgent's files at the first end message
	meshHits int
	folder   bool // the session folder existed at the first end message
}

func newFakeQA(t *testing.T, base string) (*fakeQA, *httptest.Server) {
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	f := &fakeQA{t: t, jobPriv: priv, base: base, state: "requested", brandOK: true}
	srv := httptest.NewServer(f)
	t.Cleanup(srv.Close)
	return f, srv
}

func (f *fakeQA) sign(w http.ResponseWriter, r *http.Request, body []byte) {
	a, _ := agentproto.Parse(r.Header.Get("Authorization"))
	w.Header().Set(agentproto.HeaderDownloadSignature, agentproto.SignDownload(f.jobPriv, a, r.RequestURI, sha256.Sum256(body)))
}

func (f *fakeQA) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	f.mu.Lock()
	defer f.mu.Unlock()
	switch r.URL.Path {
	case qaticket.PathEnroll:
		pub := f.jobPriv.Public().(ed25519.PublicKey)
		_ = json.NewEncoder(w).Encode(map[string]any{"jobKey": agentproto.EncodeKey(pub), "deviceId": "dev-1", "sessionId": "0a1b2c3d-0000-0000-0000-000000000001", "heartbeatSeconds": 1, "organization": "Acme"})
	case qaticket.PathBranding:
		if !f.brandOK {
			w.WriteHeader(http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"title": "Acme IT", "message": "We are here to help.", "logo": f.logo})
	case qaticket.PathStatus:
		_ = json.NewEncoder(w).Encode(map[string]any{"state": f.state})
	case agentproto.PathMeshSettings:
		f.sign(w, r, []byte("MeshID=0x1"))
		_, _ = io.WriteString(w, "MeshID=0x1")
	case agentproto.PathMeshAgent:
		f.meshHits++
		f.sign(w, r, []byte("fake meshagent"))
		_, _ = io.WriteString(w, "fake meshagent")
	case qaticket.PathEnd:
		var in map[string]any
		_ = json.Unmarshal(body, &in)
		if len(f.ends) == 0 {
			dir := filepath.Join(f.base, FolderPrefix+"0a1b2c3d-0000-0000-0000-000000000001")
			_, err := os.Stat(dir)
			f.folder = err == nil
			m, _ := filepath.Glob(filepath.Join(dir, "mesh", "*"))
			f.staged = len(m) > 0
		}
		f.ends = append(f.ends, in)
		w.WriteHeader(http.StatusNoContent)
	default:
		w.WriteHeader(http.StatusNotFound)
	}
}

func ticketFile(t *testing.T, withTicket bool) string {
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	f := filepath.Join(t.TempDir(), "runner")
	b := []byte("exe")
	if withTicket {
		tk, _ := qaticket.Sign(key, qaticket.Ticket{Link: "l", Server: "https://rmm.example.test", Expiry: time.Now().Add(time.Hour).Unix()})
		b = append(b, tk...)
	}
	if err := os.WriteFile(f, b, 0o700); err != nil {
		t.Fatal(err)
	}
	return f
}

// until waits for cond; the splash is driven from a goroutine like the window.
func until(t *testing.T, what string, cond func() bool) {
	t.Helper()
	for i := 0; i < 500; i++ {
		if cond() {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for %s", what)
}

func step(ui *splash.Machine) splash.Step { return ui.View().Step }

func logoB64(t *testing.T) string {
	img := image.NewNRGBA(image.Rect(0, 0, 32, 32))
	for i := range img.Pix {
		img.Pix[i] = 200
	}
	img.SetNRGBA(1, 1, color.NRGBA{R: 1, A: 255})
	var b bytes.Buffer
	if err := png.Encode(&b, img); err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(b.Bytes())
}

func runUI(t *testing.T, o Options) (*bytes.Buffer, error) {
	var out bytes.Buffer
	o.Out = &out
	if o.Poll == 0 {
		o.Poll = 20 * time.Millisecond
	}
	o.In = strings.NewReader("") // a terminal answer must never be read
	done := make(chan error, 1)
	go func() { done <- Run(context.Background(), o) }()
	select {
	case err := <-done:
		return &out, err
	case <-time.After(20 * time.Second):
		t.Fatal("the run did not end")
		return nil, nil
	}
}

func TestSplashConsentDenyAsksTheWindowAndSendsNothing(t *testing.T) {
	ui := splash.New()
	go func() {
		until(t, "consent", func() bool { return step(ui) == splash.StepConsent })
		v := ui.View()
		// The code is shown only after the user allows, so the consent view
		// carries none (ADR-0145); it does say one is coming.
		if v.Code != "" || !strings.Contains(v.Detail, "rmm.example.test") || !strings.Contains(v.Detail, "six-digit code") || len(v.Buttons) != 2 {
			t.Errorf("consent view: %+v", v)
		}
		ui.Click(splash.BtnDeny, "")
	}()
	base := t.TempDir()
	out, err := runUI(t, Options{Self: ticketFile(t, true), BaseDir: base, UI: ui, NoMesh: true})
	if !errors.Is(err, ErrDeclined) {
		t.Fatalf("err %v", err)
	}
	if v := ui.View(); v.Step != splash.StepEnded || !strings.Contains(v.Detail, "Nothing was sent") {
		t.Errorf("final view: %+v", v)
	}
	if m, _ := filepath.Glob(filepath.Join(base, FolderPrefix+"*")); len(m) != 0 {
		t.Error("a folder was made before consent")
	}
	if strings.Contains(out.String(), "Type YES") {
		t.Error("the terminal prompt was written beside the window")
	}
}

func TestSplashClosingTheWindowDuringConsentDenies(t *testing.T) {
	ui := splash.New()
	go func() {
		until(t, "consent", func() bool { return step(ui) == splash.StepConsent })
		ui.CloseRequested()
	}()
	_, err := runUI(t, Options{Self: ticketFile(t, true), BaseDir: t.TempDir(), UI: ui, NoMesh: true})
	if !errors.Is(err, ErrDeclined) {
		t.Fatalf("err %v", err)
	}
}

// A program with no ticket asks for the link code in the window.
func TestSplashPromptsForTheLinkCode(t *testing.T) {
	ui := splash.New()
	go func() {
		until(t, "prompt", func() bool { return step(ui) == splash.StepPrompt })
		if v := ui.View(); v.Input == "" || !strings.Contains(v.Input, "Link code") {
			t.Errorf("prompt view: %+v", v)
		}
		ui.Click(splash.BtnOK, "7K4-MQ9-2XR")
		until(t, "consent", func() bool { return step(ui) == splash.StepConsent })
		ui.Click(splash.BtnDeny, "")
	}()
	_, err := runUI(t, Options{Self: ticketFile(t, false), BaseDir: t.TempDir(), UI: ui, NoMesh: true, Server: "https://rmm.example.test"})
	if !errors.Is(err, ErrDeclined) {
		t.Fatalf("err %v", err)
	}
}

func TestSplashLinkCodePromptCancelEnds(t *testing.T) {
	ui := splash.New()
	go func() {
		until(t, "prompt", func() bool { return step(ui) == splash.StepPrompt })
		ui.Click(splash.BtnCancel, "")
	}()
	_, err := runUI(t, Options{Self: ticketFile(t, false), BaseDir: t.TempDir(), UI: ui, NoMesh: true, Server: "https://rmm.example.test"})
	if !errors.Is(err, ErrDeclined) {
		t.Fatalf("err %v", err)
	}
}

// The branded splash: the default shows first, the server's brand is swapped in
// after consent, MeshAgent is downloaded while the technician has not accepted,
// the user's End session ends the session, and the server hears of the end
// before the cleanup report, while the folder is still there.
func TestSplashSessionBrandingMeshBeforeAcceptAndEndAtOnce(t *testing.T) {
	base := t.TempDir()
	f, srv := newFakeQA(t, base)
	f.logo = logoB64(t)
	ui := splash.New()
	if v := ui.View(); v.Title != splash.DefaultTitle || v.Logo == nil {
		t.Fatalf("the default splash is not showing: %+v", v)
	}
	go func() {
		until(t, "consent", func() bool { return step(ui) == splash.StepConsent })
		if ui.View().Title != splash.DefaultTitle {
			t.Error("the brand was shown before the user consented")
		}
		ui.Click(splash.BtnAllow, "")
		until(t, "waiting", func() bool { return step(ui) == splash.StepWaiting })
		until(t, "brand", func() bool { return ui.View().Title == "Acme IT" })
		if v := ui.View(); v.Message != "We are here to help." || v.Logo == nil || v.Code == "" {
			t.Errorf("brand view: %+v", v)
		}
		until(t, "MeshAgent staged", func() bool {
			f.mu.Lock()
			defer f.mu.Unlock()
			return f.meshHits > 0
		})
		// Still waiting for the technician: the user ends the session.
		time.Sleep(100 * time.Millisecond)
		ui.Click(splash.BtnEnd, "")
	}()
	_, err := runUI(t, Options{Self: ticketFile(t, true), BaseDir: base, UI: ui, Server: srv.URL})
	if err != nil {
		t.Fatalf("err %v", err)
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.ends) != 2 {
		t.Fatalf("end messages: %d", len(f.ends))
	}
	if f.ends[0]["cleanup"] != nil || f.ends[0]["reason"] != "user" || f.ends[1]["cleanup"] == nil {
		t.Errorf("the first end must come before the cleanup, with no report: %v", f.ends)
	}
	if !f.folder || !f.staged {
		t.Errorf("at the first end message the folder held %v and MeshAgent staged %v", f.folder, f.staged)
	}
	if v := ui.View(); v.Step != splash.StepEnded || !strings.Contains(v.Detail, "removed") {
		t.Errorf("final view: %+v", v)
	}
	if _, err := os.Stat(filepath.Join(base, FolderPrefix+"0a1b2c3d-0000-0000-0000-000000000001")); !os.IsNotExist(err) {
		t.Error("the session folder was left")
	}
}

// A branding that cannot be fetched leaves the default and the session goes on.
func TestSplashBrandingFailureKeepsTheDefault(t *testing.T) {
	base := t.TempDir()
	f, srv := newFakeQA(t, base)
	f.brandOK = false
	ui := splash.New()
	go func() {
		until(t, "consent", func() bool { return step(ui) == splash.StepConsent })
		ui.Click(splash.BtnAllow, "")
		until(t, "waiting", func() bool { return step(ui) == splash.StepWaiting })
		time.Sleep(200 * time.Millisecond)
		if v := ui.View(); v.Title != splash.DefaultTitle || v.Step != splash.StepWaiting {
			t.Errorf("the default did not stay: %+v", v)
		}
		ui.CloseRequested() // the window's close button while waiting ends the session
	}()
	out, err := runUI(t, Options{Self: ticketFile(t, true), BaseDir: base, UI: ui, Server: srv.URL, NoMesh: true})
	if err != nil {
		t.Fatalf("err %v", err)
	}
	if !strings.Contains(out.String(), "branding not fetched") {
		t.Errorf("the support log does not say: %s", out.String())
	}
}

// The technician accepts, the user sees the active session and the end warning,
// and the session ending at the server ends the splash's session.
func TestSplashActiveAndServerEnd(t *testing.T) {
	base := t.TempDir()
	f, srv := newFakeQA(t, base)
	ui := splash.New()
	go func() {
		until(t, "consent", func() bool { return step(ui) == splash.StepConsent })
		ui.Click(splash.BtnAllow, "")
		until(t, "waiting", func() bool { return step(ui) == splash.StepWaiting })
		f.mu.Lock()
		f.state = "active"
		f.mu.Unlock()
		until(t, "active", func() bool { return step(ui) == splash.StepActive })
		if v := ui.View(); len(v.Buttons) != 1 || v.Buttons[0].ID != splash.BtnEnd {
			t.Errorf("active view: %+v", v)
		}
		f.mu.Lock()
		f.state = "ended"
		f.mu.Unlock()
	}()
	_, err := runUI(t, Options{Self: ticketFile(t, true), BaseDir: base, UI: ui, Server: srv.URL, NoMesh: true})
	if err != nil {
		t.Fatalf("err %v", err)
	}
	if v := ui.View(); v.Step != splash.StepEnded {
		t.Errorf("final view: %+v", v)
	}
}

func TestSplashErrorIsShownInTheWindow(t *testing.T) {
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	tk, _ := qaticket.Sign(key, qaticket.Ticket{Link: "l", Server: "https://rmm.example.test", Expiry: time.Now().Add(-time.Hour).Unix()})
	f := filepath.Join(t.TempDir(), "runner")
	if err := os.WriteFile(f, append([]byte("exe"), tk...), 0o700); err != nil {
		t.Fatal(err)
	}
	ui := splash.New()
	_, err := runUI(t, Options{Self: f, BaseDir: t.TempDir(), UI: ui, NoMesh: true})
	if err == nil || ui.View().Step != splash.StepError || !strings.Contains(ui.View().Detail, "expired") {
		t.Fatalf("err %v, view %+v", err, ui.View())
	}
}

func TestDecodeLogoRefusesWhatIsNotSmallAndPlain(t *testing.T) {
	if _, err := decodeLogo(logoB64(t)); err != nil {
		t.Fatal(err)
	}
	big := image.NewNRGBA(image.Rect(0, 0, maxLogoSide+1, 1))
	var b bytes.Buffer
	_ = png.Encode(&b, big)
	for name, in := range map[string]string{
		"not base64": "***",
		"not a png":  base64.StdEncoding.EncodeToString([]byte("GIF89a....")),
		"too wide":   base64.StdEncoding.EncodeToString(b.Bytes()),
		"truncated":  base64.StdEncoding.EncodeToString(b.Bytes()[:20]),
		"huge text":  strings.Repeat("A", 1<<20+4),
	} {
		if _, err := decodeLogo(in); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
}

// While the technician has not accepted, the runner asks the server to hold its
// poll, and the user's End session ends a held one at once.
func TestWaitingPollIsHeldAndEndSessionCutsItShort(t *testing.T) {
	base := t.TempDir()
	f, srv := newFakeQA(t, base)
	held := make(chan struct{}, 1)
	release := make(chan struct{})
	defer close(release)
	inner := srv.Config.Handler
	srv.Config.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == qaticket.PathStatus {
			body, _ := io.ReadAll(r.Body)
			if strings.Contains(string(body), `"waitSeconds":10`) {
				select {
				case held <- struct{}{}:
				default:
				}
				select {
				case <-r.Context().Done():
				case <-release:
				}
				return
			}
			r.Body = io.NopCloser(bytes.NewReader(body))
		}
		inner.ServeHTTP(w, r)
	})
	ui := splash.New()
	go func() {
		until(t, "consent", func() bool { return step(ui) == splash.StepConsent })
		ui.Click(splash.BtnAllow, "")
		select {
		case <-held:
		case <-time.After(5 * time.Second):
			t.Error("no held poll was asked for")
		}
		ui.CloseRequested()
	}()
	began := time.Now()
	if _, err := runUI(t, Options{Self: ticketFile(t, true), BaseDir: base, UI: ui, Server: srv.URL, NoMesh: true}); err != nil && !errors.Is(err, ErrDeclined) {
		t.Fatalf("err %v", err)
	}
	if time.Since(began) > 9*time.Second {
		t.Error("End session waited for the held poll")
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if len(f.ends) == 0 || f.ends[0]["reason"] != "user" {
		t.Errorf("ends: %+v", f.ends)
	}
}

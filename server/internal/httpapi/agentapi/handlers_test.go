package agentapi

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
)

// What the Quick Assist, packet-capture and move handlers do with a request
// that is already authenticated: they are called as the signature check calls
// them, with the device it found, over stand-ins for their services.

// qaFake answers every call with err, and keeps who asked for what.
type qaFake struct {
	err        error
	device     uuid.UUID
	calls      []string
	conversion *quickassist.Conversion
}

func (f *qaFake) call(name string, device uuid.UUID) error {
	f.calls, f.device = append(f.calls, name), device
	return f.err
}

func (f *qaFake) Enroll(context.Context, netip.Addr, quickassist.EnrollRequest) (*quickassist.EnrollResult, error) {
	return &quickassist.EnrollResult{DeviceID: "d"}, f.call("enroll", uuid.Nil)
}

func (f *qaFake) StatusWait(_ context.Context, d uuid.UUID, _ time.Duration) (*quickassist.RunnerState, error) {
	return &quickassist.RunnerState{State: "waiting"}, f.call("status", d)
}

func (f *qaFake) SetMeshNode(_ context.Context, d uuid.UUID, node string, s quickassist.MeshSteps) error {
	return f.call("mesh "+node+" "+time.Duration(s.MeshStartedMs).String(), d)
}

func (f *qaFake) SetEngineSteps(_ context.Context, d uuid.UUID, _ quickassist.EngineSteps) error {
	return f.call("engine", d)
}

func (f *qaFake) RunnerStream(_ http.ResponseWriter, _ *http.Request, d uuid.UUID) error {
	return f.call("stream", d)
}

func (f *qaFake) FallbackToMesh(_ context.Context, d uuid.UUID, reason string) error {
	return f.call("fallback "+reason, d)
}

func (f *qaFake) InstallConsent(_ context.Context, d uuid.UUID, _ netip.Addr, _ bool) (*quickassist.Conversion, error) {
	return f.conversion, f.call("install", d)
}

func (f *qaFake) Converted(_ context.Context, d uuid.UUID, _ netip.Addr) error {
	return f.call("converted", d)
}

func (f *qaFake) RunnerEnd(_ context.Context, d uuid.UUID, _ netip.Addr, reason string, _ *quickassist.Cleanup) error {
	return f.call("end "+reason, d)
}

func (f *qaFake) RunnerBranding(context.Context) (quickassist.RunnerBranding, error) {
	return quickassist.RunnerBranding{}, f.call("branding", uuid.Nil)
}

func (f *qaFake) RunnerConfig(context.Context) (quickassist.RunnerConfig, error) {
	return quickassist.RunnerConfig{}, f.call("config", uuid.Nil)
}

func (f *qaFake) SubmitCode(_ context.Context, d uuid.UUID, code string) error {
	return f.call("submitcode "+code, d)
}

func jsonRequest(body string) *http.Request {
	r := httptest.NewRequest(http.MethodPost, "/", strings.NewReader(body))
	r.Header.Set("Content-Type", "application/json")
	return r
}

func TestQuickAssistHandlers(t *testing.T) {
	d := &agents.Device{ID: uuid.New()}
	f := &qaFake{}
	a := (&API{}).WithQuickAssist(f)
	type handler func(http.ResponseWriter, *http.Request, *agents.Device, []byte) error
	for _, c := range []struct {
		name, body, call string
		h                handler
		status           int
	}{
		{"status", `{}`, "status", a.qaStatus, http.StatusOK},
		{"branding", `{}`, "branding", a.qaBranding, http.StatusOK},
		{"end", `{"reason":"user"}`, "end user", a.qaEnd, http.StatusNoContent},
		{"install", `{"accept":false}`, "install", a.qaInstall, http.StatusOK},
		{"converted", `{}`, "converted", a.qaConverted, http.StatusNoContent},
		{"mesh", `{"nodeId":"n1","meshStartedMs":5}`, "mesh n1 5ns", a.qaMesh, http.StatusNoContent},
		{"engine", `{}`, "engine", a.qaEngine, http.StatusNoContent},
		{"fallback", `{"reason":"slow"}`, "fallback slow", a.qaFallback, http.StatusNoContent},
		{"direct", `{}`, "stream", a.qaDirect, http.StatusOK},
		{"submitcode", `{"code":"123456"}`, "submitcode 123456", a.qaSubmitCode, http.StatusNoContent},
	} {
		f.err, f.calls = nil, nil
		w := httptest.NewRecorder()
		if err := c.h(w, jsonRequest(c.body), d, []byte(c.body)); err != nil || w.Code != c.status {
			t.Errorf("%s: %v, status %d, want %d", c.name, err, w.Code, c.status)
		}
		if len(f.calls) != 1 || f.calls[0] != c.call {
			t.Errorf("%s: the service was asked %q, want %q", c.name, f.calls, c.call)
		}
		if c.name != "branding" && f.device != d.ID {
			t.Errorf("%s: for device %s, want the signer's %s", c.name, f.device, d.ID)
		}
		// What the service refuses is answered as the refusal, not as done.
		f.err = quickassist.ErrTicket
		w = httptest.NewRecorder()
		if err := c.h(w, jsonRequest(c.body), d, []byte(c.body)); !errors.Is(err, errQATicket) || w.Body.Len() != 0 {
			t.Errorf("%s: %v, body %q; want the ticket refusal", c.name, err, w.Body)
		}
	}

	// A body that cannot be read reaches no service.
	f.err, f.calls = nil, nil
	for name, h := range map[string]handler{"end": a.qaEnd, "install": a.qaInstall, "mesh": a.qaMesh, "engine": a.qaEngine, "fallback": a.qaFallback} {
		var he *httpapi.Error
		if err := h(httptest.NewRecorder(), jsonRequest(`no`), d, []byte(`no`)); !errors.As(err, &he) || he.Status != http.StatusBadRequest {
			t.Errorf("%s with a bad body: %v", name, err)
		}
	}
	if len(f.calls) != 0 {
		t.Errorf("bad bodies reached the service: %q", f.calls)
	}

	// Enrollment, which is not signed: the runner has only its ticket.
	w := httptest.NewRecorder()
	if err := a.qaEnroll(w, jsonRequest(`{}`)); err != nil || w.Code != http.StatusCreated {
		t.Errorf("enroll: %v, status %d", err, w.Code)
	}
	f.err = quickassist.ErrRateLimited
	if err := a.qaEnroll(httptest.NewRecorder(), jsonRequest(`{}`)); !errors.Is(err, errRateLimited) {
		t.Errorf("enroll over the limit: %v", err)
	}
	var he *httpapi.Error
	if err := a.qaEnroll(httptest.NewRecorder(), jsonRequest(`no`)); !errors.As(err, &he) || he.Status != http.StatusBadRequest {
		t.Errorf("enroll with a bad body: %v", err)
	}

	// The runner configuration, which is not signed either.
	f.err, f.calls = nil, nil
	w = httptest.NewRecorder()
	if err := a.qaConfig(w, jsonRequest(`{}`)); err != nil || w.Code != http.StatusOK {
		t.Errorf("config: %v, status %d", err, w.Code)
	}
	if len(f.calls) != 1 || f.calls[0] != "config" {
		t.Errorf("config asked %q", f.calls)
	}

	// A wrong code is answered 422 with the tries left, not as the ticket refusal.
	f.err = &quickassist.ErrWrongCode{Left: 2}
	w = httptest.NewRecorder()
	if err := a.qaSubmitCode(w, jsonRequest(`{"code":"000000"}`), d, []byte(`{"code":"000000"}`)); !errors.As(err, &he) || he.Status != http.StatusUnprocessableEntity {
		t.Errorf("wrong code: %v (status %v)", err, he)
	}
}

type captureFake struct {
	err    error
	offset int64
	calls  int
}

func (f *captureFake) AgentStatus(context.Context, uuid.UUID, uuid.UUID) (agentproto.CaptureStatus, error) {
	f.calls++
	return agentproto.CaptureStatus{}, f.err
}

func (f *captureFake) AgentChunk(_ context.Context, _, _ uuid.UUID, offset int64, _ []byte) error {
	f.calls++
	f.offset = offset
	return f.err
}

func (f *captureFake) AgentDone(context.Context, uuid.UUID, uuid.UUID, agentproto.CaptureDone) error {
	f.calls++
	return f.err
}

func TestCaptureHandlers(t *testing.T) {
	d := &agents.Device{ID: uuid.New()}
	f := &captureFake{}
	a := (&API{}).WithCaptures(f)
	request := func(id, query string) *http.Request {
		r := jsonRequest(`{}`)
		r.URL.RawQuery = query
		r.SetPathValue("id", id)
		return r
	}
	id := uuid.NewString()

	w := httptest.NewRecorder()
	if err := a.captureData(w, request(id, "offset=42"), d, []byte("x")); err != nil || w.Code != http.StatusNoContent || f.offset != 42 {
		t.Errorf("a chunk: %v, status %d, offset %d", err, w.Code, f.offset)
	}
	for name, call := range map[string]func(*http.Request) error{
		"status": func(r *http.Request) error { return a.captureStatus(httptest.NewRecorder(), r, d, nil) },
		"data":   func(r *http.Request) error { return a.captureData(httptest.NewRecorder(), r, d, nil) },
		"done":   func(r *http.Request) error { return a.captureDone(httptest.NewRecorder(), r, d, []byte(`{}`)) },
	} {
		f.err, f.calls = nil, 0
		if err := call(request(id, "offset=0")); err != nil || f.calls != 1 {
			t.Errorf("%s: %v after %d calls", name, err, f.calls)
		}
		f.err = errors.New("the store refuses")
		if err := call(request(id, "offset=0")); !errors.Is(err, f.err) {
			t.Errorf("%s refused: %v", name, err)
		}
		f.calls = 0
		if err := call(request("not-a-uuid", "offset=0")); !errors.Is(err, httpapi.ErrNotFound) || f.calls != 0 {
			t.Errorf("%s with no id: %v after %d calls", name, err, f.calls)
		}
	}
	f.calls = 0
	for _, offset := range []string{"", "offset=-1", "offset=x"} {
		var he *httpapi.Error
		if err := a.captureData(httptest.NewRecorder(), request(id, offset), d, nil); !errors.As(err, &he) || he.Status != http.StatusBadRequest {
			t.Errorf("offset %q: %v", offset, err)
		}
	}
	if err := a.captureDone(httptest.NewRecorder(), request(id, ""), d, []byte(`no`)); err == nil || f.calls != 0 {
		t.Errorf("a bad report: %v after %d calls", err, f.calls)
	}
}

type movesFake struct {
	to    string
	err   error
	asked []string
}

func (f *movesFake) TargetFor(_ context.Context, origin string) (string, time.Time, bool, error) {
	f.asked = append(f.asked, origin)
	return f.to, time.Time{}, false, f.err
}

// An instruction is made only for an agent that is still here and announced
// that it can move, from the address its request arrived on.
func TestNoMoveInstruction(t *testing.T) {
	f := &movesFake{}
	a := (&API{log: discard()}).WithMoves(f)
	r := httptest.NewRequest(http.MethodPost, "https://rmm.example.com/", nil)
	d := &agents.Device{ID: uuid.New()}
	can := []string{agentproto.CapMoveEasyRMM}

	if a.moveInstruction(r, &agents.Device{Retired: true}, can) != nil || len(f.asked) != 0 {
		t.Errorf("a retired device: asked %q", f.asked)
	}
	bad := httptest.NewRequest(http.MethodPost, "/", nil)
	bad.Host = "not a host"
	if a.moveInstruction(bad, d, can) != nil || len(f.asked) != 0 {
		t.Errorf("a request on no usable address: asked %q", f.asked)
	}
	if a.moveInstruction(r, d, nil) != nil || len(f.asked) != 0 {
		t.Errorf("an agent that cannot move: asked %q", f.asked)
	}
	if a.moveInstruction(r, d, can) != nil || len(f.asked) != 1 || f.asked[0] != "https://rmm.example.com" {
		t.Errorf("no move: asked %q", f.asked)
	}
	f.err = errors.New("the moves cannot be read")
	if a.moveInstruction(r, d, can) != nil {
		t.Error("an instruction from a failed read")
	}
}

func discard() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }

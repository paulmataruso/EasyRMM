//go:build integration

package quickassist_test

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// relayFx is the Direct relay over the real service and database. The signed
// request and the console's session are the callers' layers; here a device
// and a caller are named by the test.
type relayFx struct {
	*fx
	srv     *httptest.Server
	mu      sync.Mutex
	callers map[string]access.Caller
}

func newRelayFx(t *testing.T) *relayFx {
	f := &relayFx{fx: newFx(t), callers: map[string]access.Caller{}}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /runner/{device}", func(w http.ResponseWriter, r *http.Request) {
		if err := f.svc.RunnerStream(w, r, uuid.MustParse(r.PathValue("device"))); err != nil {
			http.Error(w, err.Error(), http.StatusConflict)
		}
	})
	mux.HandleFunc("GET /viewer/{id}/{who}", func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		c := f.callers[r.PathValue("who")]
		f.mu.Unlock()
		if err := f.svc.ViewerStream(w, r, c, uuid.MustParse(r.PathValue("id"))); err != nil {
			http.Error(w, err.Error(), http.StatusForbidden)
		}
	})
	f.srv = httptest.NewServer(mux)
	t.Cleanup(f.srv.Close)
	return f
}

func (f *relayFx) as(name string, c access.Caller) string {
	f.mu.Lock()
	f.callers[name] = c
	f.mu.Unlock()
	return name
}

// dial returns the connection, or the HTTP status of the refusal.
func (f *relayFx) dial(path string) (*websocket.Conn, int, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	ws, resp, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(f.srv.URL, "http")+path, &websocket.DialOptions{Subprotocols: []string{qadirect.Subprotocol}})
	status := 0
	if resp != nil {
		status = resp.StatusCode
		if resp.Body != nil {
			_ = resp.Body.Close()
		}
	}
	return ws, status, err
}

func (f *relayFx) mustDial(path string) *websocket.Conn {
	f.t.Helper()
	ws, _, err := f.dial(path)
	if err != nil {
		f.t.Fatalf("dial %s: %v", path, err)
	}
	ws.SetReadLimit(qadirect.MaxFrame + 64)
	f.t.Cleanup(func() { _ = ws.CloseNow() })
	return ws
}

// directSession makes an active Direct session held by holder.
func (f *relayFx) directSession(holder access.Caller) (device, session uuid.UUID) {
	session, device = f.active(holder)
	f.exec(`UPDATE quick_assist_sessions SET engine = 'direct' WHERE id = $1`, session)
	return device, session
}

func read(t *testing.T, ws *websocket.Conn) []byte {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, b, err := ws.Read(ctx)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	return b
}

// readErr reads until the connection ends and returns its close status.
func readErr(ws *websocket.Conn) websocket.StatusCode {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	for {
		if _, _, err := ws.Read(ctx); err != nil {
			return websocket.CloseStatus(err)
		}
	}
}

func send(t *testing.T, ws *websocket.Conn, msg []byte) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := ws.Write(ctx, websocket.MessageBinary, msg); err != nil {
		t.Fatalf("write: %v", err)
	}
}

func helloMsg() []byte {
	b, _ := json.Marshal(qadirect.Hello{Version: 1, Input: true, Monitors: []qadirect.Monitor{{ID: 0, W: 800, H: 600, Primary: true}}})
	return append([]byte{qadirect.TypeHello}, b...)
}

func frameMsg(tag byte) []byte {
	return qadirect.EncodeFrame(qadirect.Frame{W: 4, H: 4, Data: []byte{0xff, 0xd8, tag}})
}

func inputMsg() []byte {
	return append([]byte{qadirect.TypeInput}, []byte(`{"t":"mv","x":1,"y":2}`)...)
}

// The relay carries the picture to the technician and the input back, tells a
// runner to send a whole picture when a viewer attaches, and replays the hello
// to a viewer that comes late.
func TestDirectRelayCarriesBothWays(t *testing.T) {
	f := newRelayFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	dev, sid := f.directSession(tech)
	runner := f.mustDial("/runner/" + dev.String())
	send(t, runner, helloMsg())
	send(t, runner, frameMsg(1)) // nobody is viewing: dropped

	viewer := f.mustDial("/viewer/" + sid.String() + "/" + f.as("tech", tech))
	if got := read(t, viewer); got[0] != qadirect.TypeHello {
		t.Fatalf("the late viewer was not given the hello: %v", got[:1])
	}
	// The runner is asked for a whole picture.
	if got := read(t, runner); got[0] != qadirect.TypeViewer || !strings.Contains(string(got[1:]), "refresh") {
		t.Fatalf("runner got %q", got)
	}
	send(t, runner, frameMsg(2))
	if got := read(t, viewer); got[0] != qadirect.TypeFrame || got[len(got)-1] != 2 {
		t.Fatalf("viewer got %v", got)
	}
	send(t, viewer, inputMsg())
	if got := read(t, runner); got[0] != qadirect.TypeInput {
		t.Fatalf("runner got %v", got)
	}
	// The view and its end are audited, with the bytes sent.
	_ = viewer.Close(websocket.StatusNormalClosure, "")
	// The runner is told to stop capturing when nobody views.
	if got := read(t, runner); got[0] != qadirect.TypeViewer || !strings.Contains(string(got[1:]), "pause") {
		t.Fatalf("runner got %q", got)
	}
	deadline := time.Now().Add(5 * time.Second)
	for len(f.actions(quickassist.ActionViewEnd)) == 0 && time.Now().Before(deadline) {
		time.Sleep(50 * time.Millisecond)
	}
	if a := f.actions("quickassist.view."); len(a) != 2 || a[0] != "quickassist.view.start:success" || a[1] != "quickassist.view.end:success" {
		t.Fatalf("audit %v", a)
	}
}

// Both ends are authenticated per session: nothing is shared before the accept,
// and a viewer must hold the session.
func TestDirectRelayRefusesWhoHasNoRight(t *testing.T) {
	f := newRelayFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	other := f.user(rbac.RoleTechnician, f.acme)
	stranger := f.user(rbac.RoleTechnician, f.globe)
	admin := f.user(rbac.RoleOrgAdmin, f.acme)

	// A session still waiting for the technician has no stream.
	res, err := f.runner(f.oneTime(tech, f.acme).Token, "123456")
	if err != nil {
		t.Fatal(err)
	}
	f.exec(`UPDATE quick_assist_sessions SET engine = 'direct' WHERE id = $1`, res.SessionID)
	if _, status, err := f.dial("/runner/" + res.DeviceID); err == nil || status != http.StatusConflict {
		t.Fatalf("a runner was served before the accept: %v", err)
	}
	if _, status, err := f.dial("/viewer/" + res.SessionID + "/" + f.as("tech", tech)); err == nil || status == http.StatusSwitchingProtocols {
		t.Fatalf("a viewer was served before the accept: %v", err)
	}
	if _, status, err := f.dial("/runner/" + uuid.NewString()); err == nil || status != http.StatusConflict {
		t.Fatalf("an unknown device was served: %v", err)
	}

	dev, sid := f.directSession(tech)
	_ = dev
	for name, c := range map[string]access.Caller{"another technician": other, "another organization": stranger} {
		if _, status, err := f.dial("/viewer/" + sid.String() + "/" + f.as(name, c)); err == nil || status == http.StatusSwitchingProtocols {
			t.Errorf("%s was served the stream: %v", name, err)
		}
	}
	// Whoever may take sessions over holds it too.
	ws := f.mustDial("/viewer/" + sid.String() + "/" + f.as("admin", admin))
	_ = ws.Close(websocket.StatusNormalClosure, "")

	// A MeshAgent session has no Direct stream.
	sid2, dev2 := f.active(tech)
	if _, status, err := f.dial("/runner/" + dev2.String()); err == nil || status != http.StatusConflict {
		t.Fatalf("a MeshAgent session's runner was served: %v", err)
	}
	if _, status, err := f.dial("/viewer/" + sid2.String() + "/tech"); err == nil || status == http.StatusSwitchingProtocols {
		t.Fatalf("a MeshAgent session's viewer was served: %v", err)
	}
}

// One session's pictures never reach another session's viewer, and neither
// does its input reach another session's runner.
func TestDirectRelayNeverCrossesSessions(t *testing.T) {
	f := newRelayFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	devA, sidA := f.directSession(tech)
	devB, sidB := f.directSession(tech)
	who := f.as("tech", tech)
	rA, rB := f.mustDial("/runner/"+devA.String()), f.mustDial("/runner/"+devB.String())
	vA, vB := f.mustDial("/viewer/"+sidA.String()+"/"+who), f.mustDial("/viewer/"+sidB.String()+"/"+who)
	read(t, rA) // the refresh each runner is asked for
	read(t, rB)
	send(t, rA, frameMsg(0xA))
	send(t, rB, frameMsg(0xB))
	if got := read(t, vA); got[len(got)-1] != 0xA {
		t.Fatalf("viewer A got B's picture: %v", got)
	}
	if got := read(t, vB); got[len(got)-1] != 0xB {
		t.Fatalf("viewer B got A's picture: %v", got)
	}
	send(t, vA, inputMsg())
	send(t, rB, frameMsg(0xC)) // B's runner goes on; if A's input had leaked it would be read first
	if got := read(t, rA); got[0] != qadirect.TypeInput {
		t.Fatalf("runner A got %v", got)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	if _, b, err := rB.Read(ctx); err == nil {
		t.Fatalf("runner B got %v", b)
	}
}

// A message the relay does not carry cuts the connection.
func TestDirectRelayRefusesWrongMessages(t *testing.T) {
	f := newRelayFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	dev, sid := f.directSession(tech)
	runner := f.mustDial("/runner/" + dev.String())
	viewer := f.mustDial("/viewer/" + sid.String() + "/" + f.as("tech", tech))
	read(t, runner)              // refresh
	send(t, viewer, frameMsg(1)) // a viewer cannot send pictures
	if c := readErr(viewer); c != websocket.StatusPolicyViolation {
		t.Fatalf("viewer closed with %v", c)
	}
	viewer = f.mustDial("/viewer/" + sid.String() + "/tech")
	read(t, runner)             // refresh
	send(t, runner, inputMsg()) // a runner cannot send input
	if c := readErr(runner); c != websocket.StatusPolicyViolation {
		t.Fatalf("runner closed with %v", c)
	}
	_ = viewer
	runner = f.mustDial("/runner/" + dev.String())
	send(t, runner, []byte{qadirect.TypeFrame, 0, 0}) // a malformed frame
	if c := readErr(runner); c != websocket.StatusPolicyViolation {
		t.Fatalf("runner closed with %v", c)
	}
}

// Keys and clicks come at a limited rate: the rest are dropped, and a viewer
// that goes on is cut off.
func TestDirectRelayLimitsInput(t *testing.T) {
	f := newRelayFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	dev, sid := f.directSession(tech)
	runner := f.mustDial("/runner/" + dev.String())
	viewer := f.mustDial("/viewer/" + sid.String() + "/" + f.as("tech", tech))
	read(t, runner)
	got := make(chan int, 1)
	go func() {
		n := 0
		for {
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			_, _, err := runner.Read(ctx)
			cancel()
			if err != nil {
				got <- n
				return
			}
			n++
		}
	}()
	const sent = 5000
	for range sent {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		err := viewer.Write(ctx, websocket.MessageBinary, inputMsg())
		cancel()
		if err != nil {
			break
		}
	}
	if c := readErr(viewer); c != websocket.StatusPolicyViolation {
		t.Fatalf("the flooding viewer closed with %v", c)
	}
	if n := <-got; n >= sent/2 {
		t.Fatalf("the runner got %d of %d events", n, sent)
	}
}

// The picture is slowed at the ceiling, and a frame over the size limit cuts
// the runner.
func TestDirectRelayRefusesAnOversizeFrame(t *testing.T) {
	f := newRelayFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	dev, _ := f.directSession(tech)
	runner := f.mustDial("/runner/" + dev.String())
	big := qadirect.EncodeFrame(qadirect.Frame{W: 1, H: 1, Data: make([]byte, qadirect.MaxFrame)})
	send(t, runner, big)
	if c := readErr(runner); c != websocket.StatusPolicyViolation && c != websocket.StatusMessageTooBig {
		t.Fatalf("runner closed with %v", c)
	}
}

// When the session ends nothing flows: both ends are closed at once, and a new
// connection is refused.
func TestDirectRelayCarriesNothingAfterTheSessionEnds(t *testing.T) {
	f := newRelayFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	dev, sid := f.directSession(tech)
	runner := f.mustDial("/runner/" + dev.String())
	viewer := f.mustDial("/viewer/" + sid.String() + "/" + f.as("tech", tech))
	read(t, runner)
	if err := f.svc.End(f.ctx, tech, sid); err != nil {
		t.Fatal(err)
	}
	if c := readErr(viewer); c != websocket.StatusNormalClosure {
		t.Fatalf("viewer closed with %v", c)
	}
	if c := readErr(runner); c != websocket.StatusNormalClosure {
		t.Fatalf("runner closed with %v", c)
	}
	if _, status, err := f.dial("/runner/" + dev.String()); err == nil || status == http.StatusSwitchingProtocols {
		t.Fatalf("a runner was served after the end: %v", err)
	}
	if _, status, err := f.dial("/viewer/" + sid.String() + "/tech"); err == nil || status == http.StatusSwitchingProtocols {
		t.Fatalf("a viewer was served after the end: %v", err)
	}
}

// A takeover moves the stream to the new holder: the old holder's viewer is
// cut, the runner goes on.
func TestDirectRelayFollowsTheHolder(t *testing.T) {
	f := newRelayFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	admin := f.user(rbac.RoleOrgAdmin, f.acme)
	dev, sid := f.directSession(tech)
	runner := f.mustDial("/runner/" + dev.String())
	old := f.mustDial("/viewer/" + sid.String() + "/" + f.as("tech", tech))
	read(t, runner)
	if err := f.svc.Takeover(f.ctx, admin, sid); err != nil {
		t.Fatal(err)
	}
	if c := readErr(old); c != websocket.StatusPolicyViolation {
		t.Fatalf("the old holder's viewer closed with %v", c)
	}
	fresh := f.mustDial("/viewer/" + sid.String() + "/" + f.as("admin", admin))
	// The runner was told to pause when the old viewer left, and to refresh
	// for the new one: the refresh says the new viewer is attached.
	for got := read(t, runner); !strings.Contains(string(got[1:]), "refresh"); got = read(t, runner) {
	}
	send(t, runner, frameMsg(7))
	if got := read(t, fresh); got[len(got)-1] != 7 {
		t.Fatalf("new holder got %v", got)
	}
}

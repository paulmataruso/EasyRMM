package relay

import (
	"encoding/json"
	"net"
	"os"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

func TestFronts(t *testing.T) {
	g := newGuacdFront()
	var f Front = g
	if f.Kind() != hvaccess.FrontBrowser || f.Conn() != nil {
		t.Fatal("a browser front has no connection before guacd's arrives")
	}
	select {
	case <-f.Ready():
		t.Fatal("ready before guacd connected")
	default:
	}
	a, b := net.Pipe()
	defer b.Close()
	g.attach(a)
	g.attach(b) // a second connection is ignored
	<-f.Ready()
	if f.Conn() == nil || f.Conn().(net.Conn) != a {
		t.Error("the first connection is the front's")
	}

	p := newPipeFront()
	var n Front = p
	<-n.Ready()
	if n.Kind() != hvaccess.FrontNative || n.Conn() == nil || p.clientConn() == nil {
		t.Fatal("a native front is a pipe, ready at once")
	}
	go func() { _, _ = p.clientConn().Write([]byte("hi")) }()
	buf := make([]byte, 2)
	if _, err := n.Conn().Read(buf); err != nil || string(buf) != "hi" {
		t.Errorf("the pipe carries bytes: %q %v", buf, err)
	}
	_ = n.Conn().SetWriteDeadline(time.Now().Add(-time.Second))
	if _, err := n.Conn().Write([]byte("x")); clientWriteReason(err) != hvaccess.CloseSlowViewer {
		t.Errorf("a write past its deadline is a slow viewer: %v", err)
	}
}

func TestNativeReasonTables(t *testing.T) {
	if clientWriteReason(os.ErrDeadlineExceeded) != hvaccess.CloseSlowViewer || clientWriteReason(os.ErrClosed) != hvaccess.CloseClientClosed {
		t.Error("write failures: a deadline is slow_viewer, anything else client_closed")
	}
	for denial, want := range map[string]string{
		"address_mismatch": hvaccess.CloseNotConnected, "capability_missing": hvaccess.CloseNotConnected, "expired": hvaccess.CloseNotConnected,
		"rights_removed": hvaccess.CloseRightsRemoved, "feature_off": hvaccess.CloseFeatureOff, "device_moved": hvaccess.CloseDeviceMoved,
	} {
		if got := closeFor(denial); got != want {
			t.Errorf("closeFor(%s) = %s, want %s", denial, got, want)
		}
		if _, ok := hvaccess.CloseReasonFor(closeFor(denial)); !ok {
			t.Errorf("the row's reason for %s is not a close reason of the contract", denial)
		}
	}
	for reason, want := range map[string]string{
		hvaccess.CloseDeviceMoved: "device_moved", hvaccess.CloseVMMoved: "device_moved", hvaccess.CloseAgentLost: "capability_missing", hvaccess.CloseVMStopped: "unknown",
	} {
		if got := attachDenial(reason); got != want {
			t.Errorf("attachDenial(%s) = %s, want %s", reason, got, want)
		}
	}
	if (&NativeDenied{Reason: "used"}).Error() == "" {
		t.Error("a denial has text")
	}
	if nullText("") != nil || *nullText("x") != "x" || addrFromPtr(nil).IsValid() || portFromPtr(nil) != 0 {
		t.Error("the optional helpers")
	}
	s := "10.1.2.3"
	p := 3390
	if addrFromPtr(&s).String() != s || portFromPtr(&p) != 3390 {
		t.Error("the optional helpers read a value")
	}
}

func TestJobsPerKind(t *testing.T) {
	for kind, want := range map[string][2]string{
		hvaccess.KindConsole:   {hvaccess.ActionRelayOpen, hvaccess.ActionRelayClose},
		hvaccess.KindGuestRDP:  {hvaccess.ActionRelayOpen, hvaccess.ActionRelayClose},
		hvaccess.KindDeviceRDP: {hvaccess.ActionRemoteRDPRelayOpen, hvaccess.ActionRemoteRDPRelayClose},
	} {
		o, c := jobActions(kind)
		if o != want[0] || c != want[1] {
			t.Errorf("%s: %s %s", kind, o, c)
		}
	}
	var m map[string]any
	if err := json.Unmarshal(rdpRelayOpenParams(uuid.New(), "tok"), &m); err != nil || len(m) != 3 || m["token"] != "tok" {
		t.Errorf("the device job carries a session ID, a stream path and a token only: %v %v", m, err)
	}
}

func TestNativeInputIsChecked(t *testing.T) {
	// A native request takes no credential and a device request no VM.
	if _, err := validateRequest(OpenInput{Kind: hvaccess.KindDeviceRDP, Credential: CredentialInput{Username: "x"}}, false); err == nil {
		t.Error("a native request with a credential")
	}
	if _, err := validateRequest(OpenInput{Kind: hvaccess.KindDeviceRDP}, false); err != nil {
		t.Errorf("a plain device request: %v", err)
	}
	if _, err := validateRequest(OpenInput{Kind: hvaccess.KindDeviceRDP, VMID: uuid.NewString()}, false); err == nil {
		t.Error("a device request that names a VM")
	}
	if _, err := validate(OpenInput{Kind: hvaccess.KindDeviceRDP}); err == nil {
		t.Error("the browser open of device RDP")
	}
}

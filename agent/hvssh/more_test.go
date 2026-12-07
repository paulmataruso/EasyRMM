package hvssh

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/hvrelay"
)

func cleanupParams(g *fakeGuest, over map[string]any) []byte {
	p := map[string]any{"vmId": testVM, "installId": installID, "sshAddress": guestAddr, "sshHostKey": g.fingerprint(), "guestUser": userName, "guestPassword": hostPW, "sudoPassword": sudoPW}
	for k, v := range over {
		p[k] = v
	}
	return mustJSON(p)
}

func TestAConnectionThatBreaksMidActionIsSaidPlainly(t *testing.T) {
	for _, on := range []string{"id -u", "systemctl cat", "curl -sS"} {
		g := newGuest(t)
		g.tune(func(g *fakeGuest) { g.dropOn = on })
		m, _ := g.manager(newHostView())
		r := preflight(t, g, m, nil)
		if r.OK || r.Code != "ssh_unreachable" {
			t.Errorf("drop on %q: %+v", on, r)
		}
	}
	for _, on := range []string{"id -u", "sudo -n true", "env LC_ALL=C sudo", "sh -c 'n=0"} {
		g := newGuest(t)
		g.tune(func(g *fakeGuest) { g.dropOn = on })
		m, _ := g.manager(newHostView())
		r := parse(t, m.CleanupHandler(ctx, cleanupParams(g, nil)))
		if r.OK || (r.Code != "ssh_unreachable" && r.Code != "install_failed") {
			t.Errorf("clean-up, drop on %q: %+v", on, r)
		}
	}
	g := newGuest(t)
	g.tune(func(g *fakeGuest) { g.dropOn = "id -u" })
	m, _ := g.manager(newHostView())
	if r := install(t, g, m, nil); r.OK || r.Code != "ssh_unreachable" {
		t.Errorf("install: %+v", r)
	}
}

func TestAFileThatCannotBeWrittenFailsTheInstallCleanly(t *testing.T) {
	g := newGuest(t)
	g.tune(func(g *fakeGuest) { g.failCat = true })
	m, _ := g.manager(newHostView())
	if r := install(t, g, m, nil); r.OK || r.Code != "install_failed" {
		t.Errorf("%+v", r)
	}
	// The timer cannot start.
	g2 := newGuest(t)
	g2.tune(func(g *fakeGuest) { g.dropOn = "-clean --on-active" })
	m2, _ := g2.manager(newHostView())
	if r := install(t, g2, m2, nil); r.OK {
		t.Errorf("%+v", r)
	}
	if _, _, files, _ := g2.snapshot(); len(files) != 0 {
		t.Errorf("left %v", files)
	}
}

func TestCleanupRefusedWithAWrongSudoPasswordAndBadParameters(t *testing.T) {
	g := newGuest(t)
	m, _ := g.manager(newHostView())
	r := parse(t, m.CleanupHandler(ctx, cleanupParams(g, map[string]any{"sudoPassword": "nope"})))
	if r.OK || r.Code != "sudo_password_wrong" {
		t.Errorf("%+v", r)
	}
	for name, bad := range map[string]map[string]any{
		"bad install id": {"installId": "x"},
		"bad address":    {"sshAddress": "10.0.0.1/8"},
		"bad vm":         {"vmId": "no"},
		"no account":     {"guestPassword": ""},
	} {
		if r := parse(t, m.CleanupHandler(ctx, cleanupParams(g, bad))); r.OK {
			t.Errorf("%s was accepted", name)
		}
	}
}

func TestHandlersAndTheNonHost(t *testing.T) {
	m := NewManager(Config{Host: nilHost{}})
	h := m.Handlers()
	for _, name := range []string{NativeProbe, NativePreflight, NativeInstall, NativeCleanup} {
		if h[name] == nil {
			t.Errorf("no handler for %s", name)
		}
		if !strings.HasPrefix(name, "hyperv.vm_agent_") {
			t.Errorf("%s is not a catalog name", name)
		}
	}
	// A computer that is not a Hyper-V host reads nothing, so every target is refused.
	if r := parse(t, h[NativeProbe](ctx, mustJSON(map[string]any{"vmId": testVM, "sshAddress": guestAddr}))); r.OK {
		t.Errorf("a non-host answered: %+v", r)
	}
	if NewManager(Config{}).cfg.Log == nil {
		t.Error("no default log")
	}
}

func TestASlotThatIsNeverFreeGivesUp(t *testing.T) {
	g := newGuest(t)
	m, _ := g.manager(newHostView())
	for i := 0; i < maxParallel; i++ {
		m.slot <- struct{}{}
	}
	c, cancel := context.WithTimeout(ctx, 50*time.Millisecond)
	defer cancel()
	for name, line := range map[string]string{
		"probe":     m.ProbeHandler(c, mustJSON(map[string]any{"vmId": testVM, "sshAddress": guestAddr})),
		"preflight": m.PreflightHandler(c, preflightParams(g, nil)),
		"install":   m.InstallHandler(c, installParams(g, nil)),
		"cleanup":   m.CleanupHandler(c, cleanupParams(g, nil)),
	} {
		if r := parse(t, line); r.OK || r.Code != "agent_lost" {
			t.Errorf("%s: %+v", name, r)
		}
	}
}

func TestLongOutputIsCut(t *testing.T) {
	var b limitedBuffer
	_, _ = b.Write(make([]byte, maxOutput+500))
	_, _ = b.Write([]byte("more"))
	if b.Len() != maxOutput {
		t.Errorf("kept %d bytes", b.Len())
	}
}

// nilHost is the view of a computer that is not a Hyper-V host: it reads nothing.
type nilHost struct{ *hostView }

func (nilHost) Snapshot(context.Context, string) (hvrelay.Snapshot, error) {
	return hvrelay.Snapshot{}, errors.New("not a host")
}

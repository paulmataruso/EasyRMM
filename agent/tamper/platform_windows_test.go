//go:build windows

package tamper

import (
	"testing"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/svc/mgr"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// A throwaway service of the test's own (never the agent's): the Windows CI
// runners run as an administrator, and a SYSTEM-equivalent token holds the
// rights to reset its access list.
func TestLockAndUnlockAServiceAndNoticeAReopenedList(t *testing.T) {
	m, err := mgr.Connect()
	if err != nil {
		t.Skipf("no service manager: %v", err)
	}
	defer func() { _ = m.Disconnect() }()
	const name = "EasyRMMTamperTest"
	s, err := m.CreateService(name, `C:\Windows\System32\cmd.exe`, mgr.Config{StartType: mgr.StartManual})
	if err != nil {
		t.Skipf("cannot create a service (not an administrator): %v", err)
	}
	defer func() {
		_ = s.Delete()
		_ = s.Close()
	}()
	h := s.Handle

	open, err := daclOpen(h)
	if err != nil || !open {
		t.Fatalf("a new service's list: open %v, %v", open, err)
	}
	if err := setServiceDACL(h, LockedSDDL, true); err != nil {
		t.Fatal(err)
	}
	if open, err := daclOpen(h); err != nil || open {
		t.Fatalf("a locked service's list: open %v, %v", open, err)
	}

	// The platform puts a changed start type back and reports it.
	w := &winPlatform{seen: map[string]bool{}}
	scm, err := openSCM()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = windows.CloseServiceHandle(scm) }()
	found, err := w.applyService(scm, name)
	if err != nil {
		t.Logf("apply: %v (starting cmd.exe as a service is expected to fail)", err)
	}
	var reverted bool
	for _, f := range found {
		reverted = reverted || f.Kind == agentproto.TamperProtectionReverted
	}
	if !reverted {
		t.Errorf("findings = %+v", found)
	}
	if cfg, err := s.Config(); err != nil || cfg.StartType != mgr.StartAutomatic {
		t.Errorf("start type %v, %v", cfg.StartType, err)
	}

	if err := setServiceDACL(h, DefaultSDDL, false); err != nil {
		t.Fatal(err)
	}
	if open, err := daclOpen(h); err != nil || !open {
		t.Fatalf("an unlocked service's list: open %v, %v", open, err)
	}
}

func TestSetARPWithoutAnMSIEntryDoesNothing(t *testing.T) {
	if _, err := uninstallKey(0); err == nil {
		t.Skip("the agent's MSI is installed on this machine")
	}
	for _, hide := range []bool{true, false} {
		if f, err := setARP(hide); f != "" || err != nil {
			t.Errorf("setARP(%v) = %q, %v", hide, f, err)
		}
	}
}

//go:build windows

package hvrelay

import (
	"testing"

	"golang.org/x/sys/windows/registry"
)

// The registry read, over scratch keys under HKCU (a CI runner may have Remote Desktop off, and a test must not touch the real
// settings). The real read must at least not panic and must agree with itself.
func TestReadRDPScratch(t *testing.T) {
	const base = `Software\EasyRMMTest\rdp`
	t.Cleanup(func() {
		_ = registry.DeleteKey(registry.CURRENT_USER, base+`\tcp`)
		_ = registry.DeleteKey(registry.CURRENT_USER, base)
		_ = registry.DeleteKey(registry.CURRENT_USER, `Software\EasyRMMTest`)
	})
	srv, _, err := registry.CreateKey(registry.CURRENT_USER, base, registry.ALL_ACCESS)
	if err != nil {
		t.Fatal(err)
	}
	defer srv.Close()
	tcp, _, err := registry.CreateKey(registry.CURRENT_USER, base+`\tcp`, registry.ALL_ACCESS)
	if err != nil {
		t.Fatal(err)
	}
	defer tcp.Close()

	if _, err := readRDP(registry.CURRENT_USER, base, base+`\tcp`); err == nil {
		t.Fatal("no PortNumber must be an error")
	}
	_ = tcp.SetDWordValue("PortNumber", 3390)
	st, err := readRDP(registry.CURRENT_USER, base, base+`\tcp`)
	if err != nil || st.Port != 3390 || !st.Denied {
		t.Fatalf("an absent fDenyTSConnections means off: %+v %v", st, err)
	}
	_ = srv.SetDWordValue("fDenyTSConnections", 0)
	st, err = readRDP(registry.CURRENT_USER, base, base+`\tcp`)
	if err != nil || st.Port != 3390 || st.Denied {
		t.Fatalf("%+v %v", st, err)
	}
	_ = tcp.SetDWordValue("PortNumber", 70000)
	if _, err := readRDP(registry.CURRENT_USER, base, base+`\tcp`); err == nil {
		t.Fatal("a port over 65535 was accepted")
	}
	_ = tcp.SetDWordValue("PortNumber", 0)
	if _, err := readRDP(registry.CURRENT_USER, base, base+`\tcp`); err == nil {
		t.Fatal("port 0 was accepted")
	}
	if _, err := readRDP(registry.CURRENT_USER, base+`\missing`, base+`\tcp`); err == nil {
		t.Fatal("a missing key must be an error")
	}
	if _, err := readRDP(registry.CURRENT_USER, base, base+`\missing`); err == nil {
		t.Fatal("a missing key must be an error")
	}
}

// The real registry: on a runner without Remote Desktop the answer is off or a plausible port; never a panic.
func TestWindowsRDPReal(t *testing.T) {
	st, err := NewWindowsRDP().Read()
	if err != nil {
		t.Skipf("no Remote Desktop settings on this runner: %v", err)
	}
	if st.Port < 1 || st.Port > 65535 {
		t.Fatalf("%+v", st)
	}
}

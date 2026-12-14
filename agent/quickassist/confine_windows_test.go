//go:build windows

package quickassist

import (
	"os/exec"
	"testing"

	"golang.org/x/sys/windows"
)

// The children start with no console window: rc.42's proof saw MeshAgent's console open on a standard user's desktop.
func TestConfineHidesTheConsole(t *testing.T) {
	c, err := newConfiner()
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	cmd := exec.Command("cmd.exe", "/c", "exit 0")
	c.Confine(cmd)
	if a := cmd.SysProcAttr; a == nil || !a.HideWindow || a.CreationFlags&windows.CREATE_NO_WINDOW == 0 {
		t.Fatalf("process attributes %+v: want HideWindow and CREATE_NO_WINDOW", a)
	}
	if err := cmd.Run(); err != nil {
		t.Fatalf("a confined child did not run: %v", err)
	}
}

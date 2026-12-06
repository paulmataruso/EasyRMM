package linuxfw

import (
	"bytes"
	"fmt"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
)

// A session that is open before the policy must survive it, even on a computer where nothing tracked connections
// until the policy's own rules did (the session that applies the policy is such a connection).
func TestPolicyScriptKeepsAConnectionOpenBeforeTheChange(t *testing.T) {
	l := newLab(t)
	l.listen(22, 7000)
	hold := exec.Command("ip", "netns", "exec", l.client, "python3", "-c", `
import socket, sys
s = socket.create_connection(("`+nsHostIP+`", 7000)); s.recv(100)
sys.stdin.readline(); s.sendall(b"ping\n"); print(s.recv(100).decode().strip(), flush=True)`)
	in, _ := hold.StdinPipe()
	var held bytes.Buffer
	hold.Stdout, hold.Stderr = &held, &held
	if err := hold.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = hold.Process.Kill(); _ = hold.Wait() })
	time.Sleep(500 * time.Millisecond)
	if a := l.result(append([]string{ActionPolicyApply}, l.wordsBase(uuid.NewString(), "p-allow=tcp|22|any|")...)...); !a.OK {
		t.Fatalf("apply: %+v", a)
	}
	if l.reach(7000) {
		t.Error("a new connection to a port the policy does not allow is let in")
	}
	fmt.Fprintln(in, "go")
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) && !strings.Contains(held.String(), "ping") {
		time.Sleep(100 * time.Millisecond)
	}
	if !strings.Contains(held.String(), "ping") {
		t.Errorf("the open connection did not survive the policy: %q", held.String())
	}
}

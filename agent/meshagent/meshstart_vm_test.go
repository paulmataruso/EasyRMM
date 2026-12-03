//go:build windows && vmproof

package meshagent

import (
	"context"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/windows/registry"
)

// How long MeshAgent itself takes to start and make its identity on a Windows
// computer: the part of a MeshAgent Quick Assist session that the tuning of
// the runner cannot remove (ADR-0095, "how a session starts today", steps 4
// and 5). Run on the Win11 VM, in a temp folder, with a copy of a MeshAgent
// program (QAVM_MESHAGENT), against a server that does not exist: the identity
// is made on the first start whether or not a server answers. Not part of CI.
func TestMeshAgentStartAndIdentityTime(t *testing.T) {
	src := os.Getenv("QAVM_MESHAGENT")
	if src == "" {
		t.Skip("QAVM_MESHAGENT names a copy of meshagent.exe")
	}
	runs := 8
	const name = "EasyRMMQABench"
	// A MeshAgent settings file with an address nothing listens on.
	settings := []byte("MeshName=bench\nMeshType=2\nMeshID=0x" + strings.Repeat("ab", 48) + "\nServerID=" + strings.Repeat("cd", 48) +
		"\nMeshServer=wss://127.0.0.1:1/agent.ashx\n")
	settings = WithServiceName(settings, name)
	base := t.TempDir()
	var started, identity []time.Duration
	for i := range runs {
		dir := filepath.Join(base, "run"+string(rune('a'+i)))
		m := NewManager(dir, ModeAdHoc, nil, slog.New(slog.NewTextHandler(io.Discard, nil)))
		ctx, cancel := context.WithCancel(context.Background())
		t0 := time.Now()
		err := m.Install(ctx, func(w io.Writer) error {
			f, err := os.Open(src)
			if err != nil {
				return err
			}
			defer func() { _ = f.Close() }()
			_, err = io.Copy(w, f)
			return err
		}, settings)
		if err != nil {
			cancel()
			t.Fatalf("run %d: %v", i, err)
		}
		started = append(started, time.Since(t0))
		var id string
		for time.Since(t0) < 60*time.Second {
			if id, err = m.NodeID(ctx); err == nil && id != "" {
				break
			}
			time.Sleep(250 * time.Millisecond) // the runner looks every 250 ms
		}
		if id == "" {
			cancel()
			m.Stop()
			t.Fatalf("run %d: MeshAgent made no identity in a minute (%v)", i, err)
		}
		identity = append(identity, time.Since(t0))
		cancel()
		m.Stop()
		// What MeshAgent wrote outside its folder, by this exact name only.
		for _, root := range []registry.Key{registry.LOCAL_MACHINE, registry.CURRENT_USER} {
			for _, view := range []uint32{registry.WOW64_64KEY, registry.WOW64_32KEY} {
				if k, err := registry.OpenKey(root, `SOFTWARE\Open Source\`+name, registry.READ|view); err == nil {
					_ = k.Close()
					_ = registry.DeleteKey(root, `SOFTWARE\Open Source\`+name)
				}
			}
		}
	}
	med := func(d []time.Duration) time.Duration {
		c := append([]time.Duration(nil), d...)
		sort.Slice(c, func(a, b int) bool { return c[a] < c[b] })
		return c[len(c)/2]
	}
	t.Logf("MESHAGENT on this computer, %d runs: written and started %v (median; all %v); node identity found %v (median; all %v)",
		runs, med(started), started, med(identity), identity)
}

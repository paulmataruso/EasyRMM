package meshagent

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const (
	oldServer = "wss://mesh.old.example.net:443/agent.ashx"
	newServer = "wss://mesh.example.com:443/agent.ashx"
)

func installed(t *testing.T, msh string) *Manager {
	t.Helper()
	dir := t.TempDir()
	m := &Manager{Dir: dir, Mode: ModeChild}
	for name, body := range map[string]string{m.binary(): "ELF", m.settings(): msh} {
		if err := os.WriteFile(name, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return m
}

func TestRetargetReplacesOnlyTheMeshServerLine(t *testing.T) {
	cur := "MeshName=Site\r\nMeshType=2\r\nMeshID=0xAB\r\nMeshServer=" + oldServer + "\r\nServerID=PIN1\r\nmeshServiceName=EasyRMM\r\n"
	m := installed(t, cur)
	fresh := []byte("MeshServer=" + newServer + "\nServerID=PIN1\nMeshID=0xCD\n")
	if err := m.Retarget(context.Background(), newServer, fresh); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(m.settings())
	want := strings.Replace(cur, oldServer, newServer, 1)
	if string(b) != want {
		t.Errorf("settings now:\n%q\nwant:\n%q", b, want)
	}
	if m.MeshServer() != newServer {
		t.Errorf("MeshServer() = %q", m.MeshServer())
	}
}

func TestRetargetRefusals(t *testing.T) {
	cur := "MeshID=0xAB\nMeshServer=" + oldServer + "\nServerID=PIN1\n"
	for name, c := range map[string]struct {
		fresh string
		mshx  bool
		want  string
	}{
		"fresh names another address": {"MeshServer=wss://evil.example.org:443/agent.ashx\nServerID=PIN1\n", false, "not"},
		"another pin":                 {"MeshServer=" + newServer + "\nServerID=PIN2\n", false, "ServerID"},
		"no pin":                      {"MeshServer=" + newServer + "\n", false, "ServerID"},
		"a mshx":                      {"MeshServer=" + newServer + "\nServerID=PIN1\n", true, ""},
	} {
		m := installed(t, cur)
		if c.mshx {
			_ = os.WriteFile(filepath.Join(m.Dir, "meshagent.mshx"), []byte("x"), 0o600)
		}
		err := m.Retarget(context.Background(), newServer, []byte(c.fresh))
		if err == nil || (c.mshx && !errors.Is(err, ErrMshx)) || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%s: %v", name, err)
		}
		if b, _ := os.ReadFile(m.settings()); string(b) != cur {
			t.Errorf("%s: the settings were changed: %q", name, b)
		}
	}
}

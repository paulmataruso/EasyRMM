package meshagent

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// MeshAgent follows MeshCentral's name (ADR-0061, slice 3). MeshCentral
// accepts one certificate, so MeshAgents cannot be moved one at a time: the
// server names MeshCentral's agent address in every heartbeat answer, and when
// it differs from the MeshServer line of the installed settings the agent
// writes the new line (and only that line) from the settings the server
// signed, and restarts MeshAgent.

// ErrMshx is returned when a .mshx lies beside MeshAgent: it is imported
// instead of the .msh, so changing the .msh would change nothing.
var ErrMshx = errors.New("a meshagent.mshx lies beside MeshAgent and is imported instead of meshagent.msh; the address cannot be followed")

// setting returns the value of key in MeshAgent settings, "" when absent. The
// last occurrence wins, as it does when MeshAgent reads the file.
func setting(settings []byte, key string) string {
	var v string
	for line := range strings.Lines(string(settings)) {
		k, val, ok := strings.Cut(line, "=")
		if ok && strings.EqualFold(strings.TrimSpace(k), key) {
			v = strings.TrimSpace(val)
		}
	}
	return v
}

// MeshServerOf returns the MeshServer line's value of settings.
func MeshServerOf(settings []byte) string { return setting(settings, "MeshServer") }

// withMeshServer returns settings with every MeshServer line replaced by one
// naming server, in the first line's place; every other line is kept as it is.
func withMeshServer(settings []byte, server string) []byte {
	eol := "\n"
	if bytes.Contains(settings, []byte("\r\n")) {
		eol = "\r\n"
	}
	var out bytes.Buffer
	done := false
	for line := range strings.Lines(string(settings)) {
		k, _, _ := strings.Cut(line, "=")
		if strings.EqualFold(strings.TrimSpace(k), "MeshServer") {
			if !done {
				out.WriteString("MeshServer=" + server + eol)
				done = true
			}
			continue
		}
		out.WriteString(line)
	}
	if !done {
		if out.Len() > 0 && !bytes.HasSuffix(out.Bytes(), []byte("\n")) {
			out.WriteString(eol)
		}
		out.WriteString("MeshServer=" + server + eol)
	}
	return out.Bytes()
}

// MeshServer is the MeshServer line of the installed settings, "" when there
// is none.
func (m *Manager) MeshServer() string {
	b, err := os.ReadFile(m.settings()) //nolint:gosec // MeshAgent's own directory
	if err != nil {
		return ""
	}
	return MeshServerOf(b)
}

// Retarget makes MeshAgent use the MeshCentral address want. fresh is the
// settings the server just gave, already checked against its signature: they
// must name want, and the same ServerID as the installed settings (the pin of
// MeshCentral's agent certificate), or nothing is written. Only the
// MeshServer line is replaced; the device group and the pin never change.
// MeshAgent is restarted to read it.
func (m *Manager) Retarget(ctx context.Context, want string, fresh []byte) error {
	if !m.Installed() {
		return errors.New("MeshAgent is not installed")
	}
	if _, err := os.Stat(filepath.Join(m.Dir, "meshagent.mshx")); err == nil {
		return ErrMshx
	}
	if got := MeshServerOf(fresh); got != want {
		return fmt.Errorf("the server's MeshAgent settings name %q, not %q", got, want)
	}
	cur, err := os.ReadFile(m.settings()) //nolint:gosec // MeshAgent's own directory
	if err != nil {
		return err
	}
	if id := setting(cur, "ServerID"); id == "" || id != setting(fresh, "ServerID") {
		return errors.New("the server's MeshAgent settings carry another ServerID than the installed ones; the address is not followed")
	}
	if err := os.WriteFile(m.settings(), withMeshServer(cur, want), 0o600); err != nil {
		return err
	}
	if m.asService() {
		return m.Services.Restart(ctx, m.service().Name)
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.child != nil && m.child.Process != nil {
		return m.child.Process.Signal(os.Interrupt)
	}
	return nil
}

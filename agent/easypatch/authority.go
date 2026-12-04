package easypatch

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"net/url"
	"os"
	"strings"
	"time"
)

// Following the server's certificate authority (ADR-0057, "Amended
// 2026-12-03"). A patching agent installed while EasyRMM serves its own
// authority holds that one authority for its connection to the engine (the
// MSI's SERVERCACERT, agent.conf's ServerCaCertificate). When the authority
// is replaced, the EasyRMM agent, which trusts both, sees which one the
// engine's address is served with now and gives the patching agent that one,
// then restarts its service. No repair by hand. The patching agent keeps one
// authority, as before, so older builds read what is written as they always
// did.

// BootstrapCA is where the patching agent keeps its server authority.
type BootstrapCA interface {
	// Read returns the authority's DER, nil when the agent has none (it
	// trusts the system's roots alone), and the engine's address it
	// enrolled with.
	Read() (der []byte, serverURL string, err error)
	// Write replaces the authority.
	Write(der []byte) error
}

// Fingerprint is the SHA-256 of a certificate's DER in lowercase hex, the form
// the EasyRMM agent reports its own authorities in.
func Fingerprint(der []byte) string {
	sum := sha256.Sum256(der)
	return hex.EncodeToString(sum[:])
}

// NoAuthority is what Authority reports for a patching agent that trusts the
// system's roots alone.
const NoAuthority = "none"

// Authority is the fingerprint of the authority the installed patching agent
// holds, NoAuthority when it holds none, and "" when there is no patching
// agent or its settings cannot be read.
func (i *Installer) Authority() string {
	ca := i.bootstrapCA()
	if ca == nil {
		return ""
	}
	der, _, err := ca.Read()
	switch {
	case err != nil:
		return ""
	case len(der) == 0:
		if i.Present != nil && i.Present(context.Background()) == nil {
			return ""
		}
		return NoAuthority
	}
	return Fingerprint(der)
}

func (i *Installer) bootstrapCA() BootstrapCA {
	if i.CA != nil {
		return i.CA
	}
	return defaultBootstrapCA()
}

// followEvery is how often FollowAuthority looks.
const followEvery = 5 * time.Minute

// FollowAuthority keeps the patching agent's authority equal to the one the
// engine's address is served with, until ctx ends. It acts only for a
// patching agent that holds an authority, and only to give it one the
// EasyRMM agent trusts itself.
func (i *Installer) FollowAuthority(ctx context.Context) {
	t := time.NewTimer(30 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		if err := i.followOnce(ctx); err != nil && i.Log != nil {
			i.Log.Warn("the EasyPatch agent's certificate authority was not changed", "error", err)
		}
		t.Reset(followEvery)
	}
}

// followOnce is one look.
func (i *Installer) followOnce(ctx context.Context) error {
	ca := i.bootstrapCA()
	if ca == nil || i.AgentCAs == nil {
		return nil
	}
	have, serverURL, err := ca.Read()
	if err != nil || len(have) == 0 || serverURL == "" {
		return err // nothing configured: the system's roots serve
	}
	pool := x509.NewCertPool()
	if !pool.AppendCertsFromPEM(i.AgentCAs()) {
		return nil
	}
	probe := i.Probe
	if probe == nil {
		probe = probeRoot
	}
	root, err := probe(ctx, serverURL, pool)
	if err != nil {
		return fmt.Errorf("looking at the engine's certificate: %w", err)
	}
	if Fingerprint(root.Raw) == Fingerprint(have) {
		return nil
	}
	if !root.IsCA || !root.BasicConstraintsValid {
		return errors.New("the engine's chain ends in something that is not a certificate authority")
	}
	if err := ca.Write(root.Raw); err != nil {
		return fmt.Errorf("writing the new authority: %w", err)
	}
	if i.Log != nil {
		i.Log.Info("the engine's address is served with another certificate authority; the EasyPatch agent was given it", "from", Fingerprint(have), "to", Fingerprint(root.Raw))
	}
	if i.Services == nil {
		return nil
	}
	_, re, err := i.reinstaller()
	if err != nil {
		return err
	}
	return i.Services.Restart(ctx, re.Service())
}

// probeRoot connects to the address of serverURL and returns the root of the
// chain it verified against pool.
func probeRoot(ctx context.Context, serverURL string, pool *x509.CertPool) (*x509.Certificate, error) {
	u, err := url.Parse(serverURL)
	if err != nil || u.Hostname() == "" {
		return nil, errors.New("the engine's address is not a URL")
	}
	port := u.Port()
	if port == "" {
		port = "443"
	}
	d := &tls.Dialer{
		NetDialer: &net.Dialer{Timeout: 15 * time.Second},
		Config:    &tls.Config{RootCAs: pool, ServerName: u.Hostname(), MinVersion: tls.VersionTLS12},
	}
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	conn, err := d.DialContext(ctx, "tcp", net.JoinHostPort(u.Hostname(), port))
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	st := conn.(*tls.Conn).ConnectionState()
	if len(st.VerifiedChains) == 0 || len(st.VerifiedChains[0]) == 0 {
		return nil, errors.New("no verified chain")
	}
	chain := st.VerifiedChains[0]
	return chain[len(chain)-1], nil
}

// confBootstrap is agent.conf of a Linux patching agent: KEY=value lines.
type confBootstrap struct{ path string }

func (c confBootstrap) values() (map[string]string, error) {
	f, err := os.Open(c.path)
	if errors.Is(err, os.ErrNotExist) {
		return map[string]string{}, nil
	}
	if err != nil {
		return nil, err
	}
	defer f.Close()
	out := map[string]string{}
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		k, v, ok := splitConfLine(sc.Text())
		if ok && v != "" {
			out[k] = v
		}
	}
	return out, sc.Err()
}

// splitConfLine reads one line as the patching agent does: not a comment, a
// key before the first "=", the value trimmed and unquoted.
func splitConfLine(line string) (key, value string, ok bool) {
	t := strings.TrimLeft(line, " \t")
	if t == "" || t[0] == '#' {
		return "", "", false
	}
	i := strings.IndexByte(t, '=')
	if i <= 0 {
		return "", "", false
	}
	key, value = strings.TrimSpace(t[:i]), strings.TrimSpace(t[i+1:])
	if len(value) >= 2 && (value[0] == '"' || value[0] == '\'') && value[len(value)-1] == value[0] {
		value = value[1 : len(value)-1]
	}
	return key, value, true
}

func (c confBootstrap) Read() ([]byte, string, error) {
	v, err := c.values()
	if err != nil {
		return nil, "", err
	}
	ca := v["ServerCaCertificate"]
	if ca == "" {
		return nil, v["ServerUrl"], nil
	}
	der, err := base64.StdEncoding.DecodeString(ca)
	if err != nil {
		return nil, "", fmt.Errorf("ServerCaCertificate in %s is not base64", c.path)
	}
	return der, v["ServerUrl"], nil
}

// Write replaces the ServerCaCertificate line, keeping every other line and
// the file's mode, and moves the new file into place.
func (c confBootstrap) Write(der []byte) error {
	data, err := os.ReadFile(c.path)
	if err != nil {
		return err
	}
	fi, err := os.Stat(c.path)
	if err != nil {
		return err
	}
	line := "ServerCaCertificate=" + base64.StdEncoding.EncodeToString(der)
	var out bytes.Buffer
	done := false
	for _, l := range strings.Split(strings.TrimSuffix(string(data), "\n"), "\n") {
		if k, _, ok := splitConfLine(l); ok && k == "ServerCaCertificate" {
			if !done {
				out.WriteString(line + "\n")
				done = true
			}
			continue
		}
		out.WriteString(l + "\n")
	}
	if !done {
		out.WriteString(line + "\n")
	}
	tmp := c.path + ".new"
	if err := os.WriteFile(tmp, out.Bytes(), fi.Mode().Perm()); err != nil {
		return err
	}
	if err := os.Chmod(tmp, fi.Mode().Perm()); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, c.path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return nil
}

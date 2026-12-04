package easypatch

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/pem"
	"errors"
	"math/big"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func testCA(t *testing.T, name string) *x509.Certificate {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tpl := &x509.Certificate{
		SerialNumber: big.NewInt(time.Now().UnixNano()), Subject: pkix.Name{CommonName: name},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	c, _ := x509.ParseCertificate(der)
	return c
}

func pemOfCert(c *x509.Certificate) []byte {
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: c.Raw})
}

// memCA is a patching agent's settings held in memory.
type memCA struct {
	der    []byte
	url    string
	err    error
	writes int
}

func (m *memCA) Read() ([]byte, string, error) { return m.der, m.url, m.err }
func (m *memCA) Write(der []byte) error        { m.der, m.writes = der, m.writes+1; return nil }

func TestConfFileReadAndWriteKeepEverythingElse(t *testing.T) {
	path := filepath.Join(t.TempDir(), "agent.conf")
	ca := testCA(t, "A")
	old := "# EasyPatch agent settings.\nServerUrl=https://rmm.example.com\nServerCaCertificate=\"" + base64.StdEncoding.EncodeToString(ca.Raw) + "\"\nLogLevel=Debug\n"
	if err := os.WriteFile(path, []byte(old), 0o600); err != nil {
		t.Fatal(err)
	}
	c := confBootstrap{path: path}
	der, url, err := c.Read()
	if err != nil || url != "https://rmm.example.com" || Fingerprint(der) != Fingerprint(ca.Raw) {
		t.Fatalf("read %v %q %v", Fingerprint(der), url, err)
	}
	next := testCA(t, "B")
	if err := c.Write(next.Raw); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(path)
	got := string(b)
	if !strings.Contains(got, "# EasyPatch agent settings.\n") || !strings.Contains(got, "LogLevel=Debug\n") || !strings.Contains(got, "ServerUrl=https://rmm.example.com\n") ||
		strings.Count(got, "ServerCaCertificate=") != 1 || !strings.Contains(got, base64.StdEncoding.EncodeToString(next.Raw)) {
		t.Errorf("after the write:\n%s", got)
	}
	if fi, _ := os.Stat(path); runtime.GOOS != "windows" && fi.Mode().Perm() != 0o600 { // Windows keeps no such mode
		t.Errorf("mode %v", fi.Mode().Perm())
	}
	if _, err := os.Stat(path + ".new"); !os.IsNotExist(err) {
		t.Error("a temporary file was left")
	}
	// A file with no authority gets a line; a missing file has none.
	if err := os.WriteFile(path, []byte("ServerUrl=https://x\n"), 0o640); err != nil {
		t.Fatal(err)
	}
	if err := c.Write(ca.Raw); err != nil {
		t.Fatal(err)
	}
	if der, _, _ := c.Read(); Fingerprint(der) != Fingerprint(ca.Raw) {
		t.Error("the line was not added")
	}
	if err := (confBootstrap{path: filepath.Join(t.TempDir(), "none")}).Write(ca.Raw); err == nil {
		t.Error("wrote a file that is not there")
	}
	if der, url, err := (confBootstrap{path: filepath.Join(t.TempDir(), "none")}).Read(); der != nil || url != "" || err != nil {
		t.Errorf("a missing file read %v %q %v", der, url, err)
	}
	if err := os.WriteFile(path, []byte("ServerCaCertificate=!!!\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := c.Read(); err == nil {
		t.Error("read an authority that is not base64")
	}
}

func TestAuthorityReport(t *testing.T) {
	ca := testCA(t, "A")
	mem := &memCA{der: ca.Raw}
	in := &Installer{CA: mem}
	if got := in.Authority(); got != Fingerprint(ca.Raw) {
		t.Errorf("with an authority: %q", got)
	}
	mem.der = nil
	in.Present = func(context.Context) *agentproto.EasyPatchAgent { return &agentproto.EasyPatchAgent{} }
	if got := in.Authority(); got != NoAuthority {
		t.Errorf("an agent with none: %q", got)
	}
	in.Present = func(context.Context) *agentproto.EasyPatchAgent { return nil }
	if got := in.Authority(); got != "" {
		t.Errorf("no agent: %q", got)
	}
	mem.err = errors.New("unreadable")
	if got := in.Authority(); got != "" {
		t.Errorf("unreadable: %q", got)
	}
	if got := (&Installer{}).Authority(); got != "" && defaultBootstrapCA() == nil {
		t.Errorf("no store: %q", got)
	}
}

func followFixture(t *testing.T, held *x509.Certificate, served *x509.Certificate) (*Installer, *memCA, *restarts) {
	t.Helper()
	old := testCA(t, "Old")
	mem := &memCA{der: old.Raw, url: "https://rmm.example.com"}
	if held != nil {
		mem.der = held.Raw
	}
	svc := &restarts{}
	f := newFixture(t, agentproto.EasyPatchDeb)
	sys := &repairSystem{fakeSystem: f.sys}
	in := &Installer{CA: mem, System: sys, Services: svc, Log: f.in.Log}
	in.AgentCAs = func() []byte { return append(pemOfCert(old), pemOfCert(served)...) }
	in.Probe = func(_ context.Context, url string, pool *x509.CertPool) (*x509.Certificate, error) {
		if url != "https://rmm.example.com" || pool == nil {
			t.Errorf("probed %q", url)
		}
		return served, nil
	}
	return in, mem, svc
}

func TestFollowGivesThePatchingAgentTheAuthorityTheEngineIsServedWith(t *testing.T) {
	served := testCA(t, "New")
	in, mem, svc := followFixture(t, nil, served)
	if err := in.followOnce(t.Context()); err != nil {
		t.Fatal(err)
	}
	if mem.writes != 1 || Fingerprint(mem.der) != Fingerprint(served.Raw) {
		t.Errorf("the authority was not replaced (%d writes)", mem.writes)
	}
	if len(svc.names) != 1 || svc.names[0] != "easypatch-agent.test" {
		t.Errorf("restarts %v", svc.names)
	}
	// Nothing more to do once it holds the served authority.
	if err := in.followOnce(t.Context()); err != nil || mem.writes != 1 || len(svc.names) != 1 {
		t.Errorf("a second look changed things: %v %d %d", err, mem.writes, len(svc.names))
	}
}

func TestFollowLeavesAnAgentWithoutAnAuthorityAlone(t *testing.T) {
	served := testCA(t, "New")
	in, mem, svc := followFixture(t, nil, served)
	mem.der = nil
	if err := in.followOnce(t.Context()); err != nil || mem.writes != 0 || len(svc.names) != 0 {
		t.Errorf("%v %d %v", err, mem.writes, svc.names)
	}
	in.AgentCAs = nil
	mem.der = served.Raw
	if err := in.followOnce(t.Context()); err != nil {
		t.Error(err)
	}
}

func TestFollowErrors(t *testing.T) {
	served := testCA(t, "New")
	in, mem, _ := followFixture(t, nil, served)
	in.Probe = func(context.Context, string, *x509.CertPool) (*x509.Certificate, error) {
		return nil, errors.New("connection refused")
	}
	if err := in.followOnce(t.Context()); err == nil || !strings.Contains(err.Error(), "connection refused") || mem.writes != 0 {
		t.Errorf("a failed probe: %v", err)
	}
	// A chain whose root is not an authority is not written.
	leaf := &x509.Certificate{Raw: []byte("leaf")}
	in.Probe = func(context.Context, string, *x509.CertPool) (*x509.Certificate, error) { return leaf, nil }
	if err := in.followOnce(t.Context()); err == nil || mem.writes != 0 {
		t.Errorf("a root that is not an authority: %v", err)
	}
	// The restart failing is reported after the write.
	in, mem, svc := followFixture(t, nil, served)
	svc.err = errors.New("no service manager")
	if err := in.followOnce(t.Context()); err == nil || mem.writes != 1 {
		t.Errorf("a failed restart: %v", err)
	}
	// An agent that trusts no authority of its own has nothing to give.
	in.AgentCAs = func() []byte { return []byte("not a certificate") }
	mem.der = testCA(t, "Other").Raw
	if err := in.followOnce(t.Context()); err != nil {
		t.Error(err)
	}
}

func TestFollowLoopStopsWithItsContext(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	done := make(chan struct{})
	go func() { (&Installer{}).FollowAuthority(ctx); close(done) }()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("the loop did not stop")
	}
}

func TestSplitConfLine(t *testing.T) {
	for line, want := range map[string]string{
		"A=b": "A|b", "  A = 'b' ": "A|b", "# A=b": "", "": "", "=b": "", "A": "", `A="b c"`: "A|b c",
	} {
		k, v, ok := splitConfLine(line)
		got := ""
		if ok {
			got = k + "|" + v
		}
		if got != want {
			t.Errorf("%q: %q, want %q", line, got, want)
		}
	}
}

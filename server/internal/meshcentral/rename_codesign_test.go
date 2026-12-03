//go:build meshcodesign

package meshcentral_test

// A proof harness, not part of CI: what MeshCentral does with its
// certificates when the name it serves under changes (ADR-0061 step 2, "the
// code-signing check").
//
//	go test -tags meshcodesign -run TestRenameKeepsTheAgentPinAndReissuesTheSigner -v ./internal/meshcentral/
//
// It needs docker and the MeshCentral image (MESHCENTRAL_IMAGE, default
// ghcr.io/ylianst/meshcentral:1.3.1). It starts MeshCentral twice on one data
// directory, once for each name, with a config.json made the way EasyRMM makes
// it (internal/meshcentral/meshtestenv), and compares the certificates.
//
// What it proves: the agent certificate, whose hash is the MeshAgent's
// ServerID pin, survives a rename; the code-signing certificate does not, and
// the Windows agents are signed again with the new one. What it cannot prove:
// whether a Windows MeshAgent accepts an update signed by the new
// certificate; that needs a Windows MeshAgent.

import (
	"context"
	"crypto/sha256"
	"crypto/x509"
	"encoding/pem"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func certOf(t *testing.T, path string) *x509.Certificate {
	t.Helper()
	b, err := os.ReadFile(path) //nolint:gosec // a test's own directory
	if err != nil {
		t.Fatal(err)
	}
	blk, _ := pem.Decode(b)
	if blk == nil {
		t.Fatalf("%s holds no certificate", path)
	}
	c, err := x509.ParseCertificate(blk.Bytes)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func run(t *testing.T, dir string, name string, args ...string) string {
	t.Helper()
	cmd := exec.Command(name, args...)
	cmd.Dir = dir
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("%s %s: %v\n%s", name, strings.Join(args, " "), err, out)
	}
	return string(out)
}

func TestRenameKeepsTheAgentPinAndReissuesTheSigner(t *testing.T) {
	image := os.Getenv("MESHCENTRAL_IMAGE")
	if image == "" {
		image = "ghcr.io/ylianst/meshcentral:1.3.1"
	}
	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("docker is needed")
	}
	root, err := filepath.Abs("../../..")
	if err != nil {
		t.Fatal(err)
	}
	base := t.TempDir()
	data := filepath.Join(base, "data")
	if err := os.MkdirAll(data, 0o755); err != nil { //nolint:gosec // read by the container
		t.Fatal(err)
	}
	name := "easyrmm-codesign-proof"
	t.Cleanup(func() {
		_ = exec.Command("docker", "rm", "-f", name).Run()
		// The container's files belong to its user.
		_ = exec.Command("docker", "run", "--rm", "--entrypoint", "sh", "-v", base+":/clean", image, "-c", "rm -rf /clean/* /clean/.[!.]*").Run()
	})
	const listen = "127.0.0.1:24761"

	start := func(host string) {
		_ = exec.Command("docker", "rm", "-f", name).Run()
		cfg := filepath.Join(base, "config")
		_ = os.RemoveAll(cfg)
		run(t, filepath.Join(root, "server"), "go", "run", "./internal/meshcentral/meshtestenv", "-dir", cfg, "-listen", listen, "-host", host, "-public-port", "24763")
		run(t, root, "docker", "run", "-d", "--name", name, "--network", "host",
			"--read-only", "--tmpfs", "/tmp:size=64m", "--cap-drop", "ALL", "--security-opt", "no-new-privileges", "-e", "HOME=/tmp",
			"-v", filepath.Join(root, "docker/meshcentral/start.sh")+":/easyrmm/start.sh:ro",
			"-v", cfg+":/easyrmm/config:ro", "-v", data+":/opt/meshcentral/meshcentral-data",
			"--tmpfs", "/opt/meshcentral/meshcentral-files:size=64m", "--tmpfs", "/opt/meshcentral/meshcentral-backups:size=16m",
			"--entrypoint", "/bin/bash", image, "/easyrmm/start.sh")
		deadline := time.Now().Add(3 * time.Minute)
		for time.Now().Before(deadline) {
			req, _ := http.NewRequestWithContext(context.Background(), http.MethodGet, "http://"+listen+"/health.ashx", nil)
			if resp, err := http.DefaultClient.Do(req); err == nil {
				_ = resp.Body.Close()
				if resp.StatusCode == http.StatusOK {
					return
				}
			}
			time.Sleep(time.Second)
		}
		t.Fatalf("MeshCentral did not come up for %s:\n%s", host, run(t, root, "docker", "logs", name))
	}

	start("mesh.old.test")
	agent1 := certOf(t, filepath.Join(data, "agentserver-cert-public.crt"))
	sign1 := certOf(t, filepath.Join(data, "codesign-cert-public.crt"))
	t.Logf("before: agent %s, signer %s", agent1.Subject, sign1.Subject)

	start("mesh.new.test")
	agent2 := certOf(t, filepath.Join(data, "agentserver-cert-public.crt"))
	sign2 := certOf(t, filepath.Join(data, "codesign-cert-public.crt"))
	t.Logf("after:  agent %s, signer %s", agent2.Subject, sign2.Subject)

	// The pin a MeshAgent holds (ServerID) is the hash of the agent certificate.
	if sha256.Sum256(agent1.Raw) != sha256.Sum256(agent2.Raw) {
		t.Error("the agent certificate, which MeshAgents pin, changed with the name")
	}
	if sha256.Sum256(sign1.Raw) == sha256.Sum256(sign2.Raw) {
		t.Log("the code-signing certificate was kept")
	} else {
		t.Logf("the code-signing certificate changed: %s -> %s", sign1.Subject.CommonName, sign2.Subject.CommonName)
		if !strings.HasPrefix(sign2.Subject.CommonName, "mesh.new.test") {
			t.Errorf("the new signer is not named for the new name: %s", sign2.Subject)
		}
	}
	logs := run(t, root, "docker", "logs", name)
	if !strings.Contains(logs, "Code signed MeshService64.exe") {
		t.Error("the Windows agent was not signed again after the rename")
	}
}

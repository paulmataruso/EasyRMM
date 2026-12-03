package quickassistapi

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The shell fetcher in its three forms (a plain address, an https one, a pinned
// one for an address on the server's own certificate authority) is valid shell,
// passes shellcheck where it is installed, and has no HTML escaping in it.
func TestRunScriptForms(t *testing.T) {
	forms := map[string]struct {
		server, pin string
		https       bool
		has, hasNot []string
	}{
		"http":  {"http://rmm.test", "", false, []string{"wget -q -O"}, []string{"--pinnedpubkey", "--https-only", "ca.pem"}},
		"https": {"https://rmm.example.com", "", true, []string{"--proto '=https'", "--https-only"}, []string{"--pinnedpubkey", "ca.pem"}},
		"pin":   {"https://203.0.113.10", "sha256//AbC+/=", true, []string{"--pinnedpubkey \"$PIN\"", "PIN='sha256//AbC+/='", "--ca-file \"$TMP/ca.pem\""}, []string{"wget"}},
	}
	for name, f := range forms {
		var b bytes.Buffer
		if err := runScriptTmpl.Execute(&b, struct {
			Server, Base, Pin string
			HTTPS             bool
		}{f.server, f.server + "/qa/qal_x", f.pin, f.https}); err != nil {
			t.Fatal(err)
		}
		s := b.String()
		for _, w := range f.has {
			if !strings.Contains(s, w) {
				t.Errorf("%s lacks %q", name, w)
			}
		}
		for _, w := range f.hasNot {
			if strings.Contains(s, w) {
				t.Errorf("%s has %q", name, w)
			}
		}
		if strings.Contains(s, "&#") || strings.Contains(s, "&amp;") || !strings.HasPrefix(s, "#!/bin/sh\n") {
			t.Errorf("%s: escaped or no shebang", name)
		}
		path := filepath.Join(t.TempDir(), "run.sh")
		if err := os.WriteFile(path, b.Bytes(), 0o600); err != nil {
			t.Fatal(err)
		}
		if sh, err := exec.LookPath("sh"); err == nil {
			if out, err := exec.CommandContext(t.Context(), sh, "-n", path).CombinedOutput(); err != nil {
				t.Errorf("%s: sh -n: %v\n%s", name, err, out)
			}
		}
		if sc, err := exec.LookPath("shellcheck"); err == nil {
			if out, err := exec.CommandContext(t.Context(), sc, path).CombinedOutput(); err != nil {
				t.Errorf("%s: shellcheck: %v\n%s", name, err, out)
			}
		}
	}
	for _, ok := range []string{"https://rmm.example.com", "https://[2001:db8::1]:8443", "sha256//AbC+/="} {
		if !safeInScript.MatchString(ok) {
			t.Errorf("%q refused", ok)
		}
	}
	for _, bad := range []string{"", "https://x'; rm -rf /; '", "a b", "a$(x)", "a\nb", "a\"b", "a`b"} {
		if safeInScript.MatchString(bad) {
			t.Errorf("%q accepted", bad)
		}
	}
}

func TestPageShowsHashes(t *testing.T) {
	var b bytes.Buffer
	err := pageTmpl.Execute(&b, pageData{OK: true, Organization: "Acme", Path: "/qa/x", Programs: []program{{Label: "Windows amd64", SHA256: "deadbeef", Size: 5}}})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(b.String(), "deadbeef") || !strings.Contains(b.String(), "Windows amd64") {
		t.Error("the page does not show the SHA-256")
	}
}

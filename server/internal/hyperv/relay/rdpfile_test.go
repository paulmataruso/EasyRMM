package relay

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The .rdp file for the operator's own mstsc is a golden file: its exact bytes are what a person's mstsc reads, so a change
// to one line is a change to a file under test. The file is proven with real mstsc only as an owner step (ADR-0104): the spike
// found FreeRDP does not complete a session from an imported .rdp file, so no automated client can vouch for it. Set
// UPDATE_GOLDEN=1 to write the files again and review the diff.
func TestRDPFileGolden(t *testing.T) {
	const vm = "{E6ED6ED9-1B15-4FAC-9E7A-B443EA5DC3CF}"
	for _, c := range []struct{ name, address, vm, user string }{
		{"console.rdp.golden", "10.0.0.5", vm, ""},
		{"console_user.rdp.golden", "hv1.example.org", "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf", `HV1\hvadmin`},
		{"console_v6.rdp.golden", "fd00::5", vm, ""},
	} {
		got, err := RDPFile(c.address, c.vm, c.user)
		if err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		path := filepath.Join("testdata", c.name)
		if os.Getenv("UPDATE_GOLDEN") != "" {
			if err := os.WriteFile(path, got, 0o600); err != nil {
				t.Fatal(err)
			}
			continue
		}
		want, err := os.ReadFile(path)
		if err != nil {
			t.Fatalf("%s: %v (UPDATE_GOLDEN=1 writes it)", c.name, err)
		}
		if !bytes.Equal(got, want) {
			t.Errorf("%s differs:\n got %q\nwant %q", c.name, got, want)
		}
		// Whatever the file says, it carries no secret and always ends its lines the Windows way.
		for _, line := range strings.Split(strings.TrimSuffix(string(got), "\r\n"), "\r\n") {
			if strings.ContainsAny(line, "\r\n") || strings.Contains(strings.ToLower(line), "password") {
				t.Errorf("%s: unexpected line %q", c.name, line)
			}
		}
	}
}

// What a file must never be made from.
func TestRDPFileRefusals(t *testing.T) {
	const vm = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"
	for name, args := range map[string][3]string{
		"no VM":          {"10.0.0.5", "", ""},
		"VM not a GUID":  {"10.0.0.5", "not-a-guid", ""},
		"no address":     {"", vm, ""},
		"zone":           {"fe80::1%eth0", vm, ""},
		"space in name":  {"hv 1", vm, ""},
		"line in user":   {"10.0.0.5", vm, "a\r\nb:i:1"},
		"NUL in user":    {"10.0.0.5", vm, "a\x00"},
		"long user name": {"10.0.0.5", vm, strings.Repeat("a", maxUserLen+1)},
	} {
		if b, err := RDPFile(args[0], args[1], args[2]); err == nil {
			t.Errorf("%s: made %q", name, b)
		}
	}
}

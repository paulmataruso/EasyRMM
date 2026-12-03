package logconfig

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// hardeningMarker is what ADR-0051's script writes when its audit module
// installs auditd.
const hardeningMarker = "# EasyRMM hardening (ADR-0051) installed auditd with these packages. Whoever removes\n" +
	"# auditd last (when no other rules file needs it) removes them and this file.\n" +
	"auditd/1:3.0.9-1/1700000000 libauparse0/1:3.0.9-1/1700000000\n" +
	"pkgdir\tauditd/1:3.0.9-1/1700000000\t/etc/audit\n"

func linuxWithDebianAuditd(t *testing.T, marker string) (*Linux, string, *fake) {
	t.Helper()
	f := newFake()
	l, root := newLinux(t, f)
	l.Look = func(n string) bool { return n == "apt-get" || n == "dpkg" || n == "dpkg-query" || n == "auditctl" }
	var sims []string
	l.Run = func(ctx context.Context, name string, args ...string) (string, error) {
		if name == "apt-get" && args[0] == "-s" {
			sims = append(sims, strings.Join(args, " "))
			return "Remv auditd [1:3.0]\nRemv libauparse0 [1:3.0]\n", nil
		}
		return f.run(ctx, name, args...)
	}
	if err := os.MkdirAll(filepath.Join(root, filepath.Dir(AuditdMarker)), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(root, AuditdMarker), []byte(marker), 0o644); err != nil {
		t.Fatal(err)
	}
	return l, root, f
}

func TestLoggingUndoRemovesAuditdThatHardeningInstalled(t *testing.T) {
	l, root, f := linuxWithDebianAuditd(t, hardeningMarker)
	l.Apply(context.Background()) // writes this feature's rules
	undo := l.Undo(context.Background())
	if status(undo, "auditd") != StatusRemoved {
		t.Fatalf("auditd was not removed: %+v", undo)
	}
	if _, err := os.Stat(filepath.Join(root, AuditdMarker)); err == nil {
		t.Error("the marker stayed")
	}
	removed := false
	for _, c := range f.calls {
		if strings.Contains(c, "apt-get remove -y auditd libauparse0") {
			removed = true
		}
	}
	if !removed {
		t.Errorf("the marker's packages were not what was removed: %v", f.calls)
	}
}

func TestAuditdMarkerFormsAreRead(t *testing.T) {
	for name, tc := range map[string]struct {
		body string
		want string
		ok   bool
	}{
		"hardening's":  {hardeningMarker, "auditd libauparse0", true},
		"the old one":  {"EasyRMM installed auditd\n", "auditd", true},
		"a bad token":  {"# x\nauditd/1.0/1 $(rm -rf /)\n", "", false},
		"a bare name":  {"auditd\n", "", false},
		"only a title": {"# only a comment\n", "", false},
	} {
		l, _, _ := linuxWithDebianAuditd(t, tc.body)
		names, ok := l.markerPackages()
		if ok != tc.ok || strings.Join(names, " ") != tc.want {
			t.Errorf("%s: %v %v, want %q %v", name, names, ok, tc.want, tc.ok)
		}
	}
	// A marker that cannot be read keeps auditd and says why.
	l, _, _ := linuxWithDebianAuditd(t, "auditd\n")
	l.Apply(context.Background())
	if status(l.Undo(context.Background()), "auditd") != StatusLeft {
		t.Error("auditd was removed on a marker that is not understood")
	}
}

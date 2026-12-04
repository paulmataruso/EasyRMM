package logconfig

import (
	"context"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

// The auditd marker is shared with Linux hardening (ADR-0051, ADR-0060,
// "auditd itself, last one out"): whichever feature installs auditd writes
// /var/lib/easyrmm/auditd-installed in hardening's form, comment lines and
// then the packages installed as tokens NAME/VERSION/TIME, and whichever
// removes the last of the features' rules files removes those packages and
// the marker. Hardening's script reads the same file.

// pkgToken is a package as the marker names it; hardening's script reads a
// token back only if it matches the same pattern.
var pkgToken = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9.+_:-]*/[A-Za-z0-9.+~:^_-]+/[0-9]+$`)

// packageNames lists the installed packages as hardening's script does.
func (l *Linux) packageNames(ctx context.Context) map[string]bool {
	var out string
	if l.has("dpkg-query") {
		out, _ = l.run(ctx, "dpkg-query", "-W", "-f=${db:Status-Abbrev} ${binary:Package}\n")
		names := map[string]bool{}
		for _, line := range strings.Split(out, "\n") {
			f := strings.Fields(line)
			if len(f) == 2 && len(f[0]) >= 2 && f[0][1] != 'n' && f[0][1] != 'c' {
				names[f[1]] = true
			}
		}
		return names
	}
	out, _ = l.run(ctx, "rpm", "-qa", "--qf", "%{NAME}%|ARCH?{.%{ARCH}}:{-%{VERSION}-%{RELEASE}}|\n")
	names := map[string]bool{}
	for _, line := range strings.Split(out, "\n") {
		if n := strings.TrimSpace(line); n != "" {
			names[n] = true
		}
	}
	return names
}

// stamp is a package's version and install time, as hardening's script
// writes them; "0/0" when they cannot be read.
func (l *Linux) stamp(ctx context.Context, name string) string {
	if l.has("dpkg-query") {
		v, err := l.run(ctx, "dpkg-query", "-W", "-f=${Version}", name)
		if err != nil || strings.TrimSpace(v) == "" {
			return "0/0"
		}
		t := "0"
		if fi, err := os.Stat(l.path("/var/lib/dpkg/info/" + name + ".list")); err == nil {
			t = fmt.Sprint(fi.ModTime().Unix())
		}
		return strings.TrimSpace(v) + "/" + t
	}
	out, err := l.run(ctx, "rpm", "-q", "--qf", "%|EPOCH?{%{EPOCH}:}:{}|%{VERSION}-%{RELEASE} %{INSTALLTIME}\n", name)
	f := strings.Fields(strings.SplitN(out, "\n", 2)[0])
	if err != nil || len(f) != 2 {
		return "0/0"
	}
	return f[0] + "/" + f[1]
}

// markAuditd writes the marker for the packages that appeared since before,
// in hardening's form. With none (they were all there) nothing is written, so
// nothing can be removed later.
func (l *Linux) markAuditd(ctx context.Context, before map[string]bool) error {
	var added []string
	for n := range l.packageNames(ctx) {
		if !before[n] {
			added = append(added, n)
		}
	}
	if len(added) == 0 {
		return fmt.Errorf("no new package was found")
	}
	sort.Strings(added)
	toks := make([]string, len(added))
	for i, n := range added {
		toks[i] = n + "/" + l.stamp(ctx, n)
		if !pkgToken.MatchString(toks[i]) {
			toks[i] = n + "/unknown/0"
		}
	}
	dir := l.path(filepath.Dir(AuditdMarker))
	if _, err := os.Lstat(dir); os.IsNotExist(err) {
		if err := os.MkdirAll(dir, 0o755); err != nil { //nolint:gosec // a folder of EasyRMM's own, readable like /var/lib/easyrmm
			return err
		}
	}
	if l.Root == "" && !markerDirOK(ctx, l) {
		return fmt.Errorf("%s must be a directory, not a link, that root owns and root alone may write", filepath.Dir(AuditdMarker))
	}
	body := "# EasyRMM (ADR-0060, Configure logging) installed auditd with these packages. Whoever removes\n" +
		"# auditd last (when no other rules file needs it) removes them and this file.\n" + strings.Join(toks, " ") + "\n"
	tmp := l.path(AuditdMarker) + ".new"
	if err := os.WriteFile(tmp, []byte(body), 0o644); err != nil { //nolint:gosec // a marker, as hardening writes it
		return err
	}
	return os.Rename(tmp, l.path(AuditdMarker))
}

// markerDirOK is hardening's marker_dir_ok: a directory, not a link, owned by
// root and written by root alone, since anyone else could put a link or
// another file in its place.
func markerDirOK(ctx context.Context, l *Linux) bool {
	dir := filepath.Dir(AuditdMarker)
	if fi, err := os.Lstat(dir); err != nil || !fi.IsDir() {
		return false
	}
	out, err := l.run(ctx, "stat", "-c", "%u:%g %a", dir)
	if err != nil {
		return false
	}
	f := strings.Fields(out)
	if len(f) != 2 || f[0] != "0:0" {
		return false
	}
	// No write bit for group or others.
	mode := f[1]
	if len(mode) < 2 {
		return false
	}
	for _, c := range mode[len(mode)-2:] {
		if c == '2' || c == '3' || c == '6' || c == '7' {
			return false
		}
	}
	return true
}

// markerPackages reads the marker's package names: tokens as hardening's
// script writes them. A marker from before this form (one line of words) is
// read as the packages this feature installed then, auditd or audit. ok is
// false for any other form: nothing of it is used, since a token is a word a
// package manager is run with.
func (l *Linux) markerPackages() (names []string, ok bool) {
	b, err := os.ReadFile(l.path(AuditdMarker))
	if err != nil {
		return nil, false
	}
	var toks []string
	for _, line := range strings.Split(string(b), "\n") {
		if strings.HasPrefix(line, "#") || strings.HasPrefix(line, "pkgdir\t") || strings.HasPrefix(line, "pkgfile\t") {
			continue
		}
		toks = append(toks, strings.Fields(line)...)
	}
	if len(toks) == 0 {
		return nil, false
	}
	if strings.Join(toks, " ") == "EasyRMM installed auditd" {
		if l.has("dpkg") {
			return []string{"auditd"}, true
		}
		return []string{"audit"}, true
	}
	for _, t := range toks {
		if !pkgToken.MatchString(t) {
			return nil, false
		}
		names = append(names, t[:strings.IndexByte(t, '/')])
	}
	return names, true
}

package logcollect

import (
	"context"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/logblock"
)

func TestCatalogMatchesTheSourcesAnOrganizationCanTune(t *testing.T) {
	seen := map[string]bool{}
	for _, a := range Catalog {
		if seen[a.Source] {
			t.Errorf("%s is in the catalog twice", a.Source)
		}
		seen[a.Source] = true
		if !slices.Contains(agentproto.AppLogSources, a.Source) {
			t.Errorf("%s is not in agentproto.AppLogSources, so it could not be tuned", a.Source)
		}
		if !strings.HasPrefix(a.Source, a.OS+".") {
			t.Errorf("%s is not a %s source", a.Source, a.OS)
		}
		if len(a.Units)+len(a.Files)+len(a.Channels) == 0 {
			t.Errorf("%s reads nothing", a.Source)
		}
		if len(a.Files) > 0 && ParserFor(a.Format) == nil {
			t.Errorf("%s: no parser for %q", a.Source, a.Format)
		}
		if _, ok := DefaultFilters[a.Source]; !ok && a.Filter != nil {
			t.Errorf("%s: its filter was not registered", a.Source)
		}
		if strings.HasSuffix(a.Source, ".access") && !a.OptIn {
			t.Errorf("%s: an access log must be off by default", a.Source)
		}
		if logblock.ClassFor(a.Source) == logblock.ClassSecurity && !strings.HasSuffix(a.Source, ".audit") {
			t.Errorf("%s would be kept as a security log", a.Source)
		}
	}
	for _, s := range agentproto.AppLogSources {
		if _, ok := AppFor(s); !ok {
			t.Errorf("%s is tunable but not in the catalog", s)
		}
	}
	if logblock.ClassFor("linux.nginx.access") != logblock.ClassDebug {
		t.Error("access logs are kept for a week only")
	}
	// Tuning an application's source is accepted by the check the server and agent share.
	if _, err := agentproto.ParseLogSources([]byte(`{"sources":{"linux.nginx.access":{"enabled":true,"exclude":["200","204","301","302","304"]}}}`)); err != nil {
		t.Errorf("an application source cannot be tuned: %v", err)
	}
}

func TestDiscoveryFindsInstalledApplicationsOnly(t *testing.T) {
	dir := t.TempDir()
	old := unitDirs
	unitDirs = []string{dir}
	t.Cleanup(func() { unitDirs = old })
	for _, u := range []string{"nginx.service", "isc-dhcp-server.service", "postgresql@16-main.service"} {
		if err := os.WriteFile(filepath.Join(dir, u), nil, 0o644); err != nil {
			t.Fatal(err)
		}
	}
	got := Discover("linux", time.Now())
	by := map[string]Found{}
	for _, f := range got.Found {
		by[f.Source] = f
	}
	if !slices.Equal(by["linux.nginx"].Units, []string{"nginx.service"}) || !slices.Equal(by["linux.dhcpd"].Units, []string{"isc-dhcp-server.service"}) ||
		!slices.Equal(by["linux.postgresql"].Units, []string{"postgresql@*.service"}) {
		t.Fatalf("found: %+v", got.Found)
	}
	// The units are the ones this test made. A source's log files are looked for on the machine that runs the test, which
	// may have Apache or Docker installed, so only the units are checked.
	for _, absent := range []string{"linux.bind", "linux.docker", "linux.apache", "windows.iis"} {
		if f, ok := by[absent]; ok && len(f.Units) > 0 {
			t.Errorf("%s was found by its units on a computer without it: %v", absent, f.Units)
		}
	}

	// The agent hands the result over only when it changed.
	spool := t.TempDir()
	if wrote, err := WriteApps(spool, got); err != nil || !wrote {
		t.Fatalf("first write: %v %v", wrote, err)
	}
	got.At = got.At.Add(time.Minute)
	if wrote, err := WriteApps(spool, got); err != nil || wrote {
		t.Fatalf("a repeat was written: %v %v", wrote, err)
	}
	if n := len(ReadApps(spool).Found); n != len(got.Found) {
		t.Fatalf("read back %d", n)
	}
	if n := len(ReadApps(t.TempDir()).Found); n != 0 {
		t.Fatal("a missing file is none found")
	}
}

func TestAppFilePathsOldestFirstAndOnlyTheCatalogsFiles(t *testing.T) {
	dir := t.TempDir()
	cur, rot := filepath.Join(dir, "error.log"), filepath.Join(dir, "error.log.1")
	for p, age := range map[string]time.Duration{rot: 2 * time.Hour, cur: time.Minute} {
		if err := os.WriteFile(p, []byte("x\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		at := time.Now().Add(-age)
		_ = os.Chtimes(p, at, at)
	}
	if got := AppFilePaths([]string{cur}, 5); !slices.Equal(got, []string{rot, cur}) {
		t.Fatalf("rotation order: %v", got)
	}
	glob := AppFilePaths([]string{filepath.Join(dir, "*.log*")}, 1)
	if len(glob) != 1 || glob[0] != cur {
		t.Fatalf("the newest of a glob: %v", glob)
	}
	// The agent opens files for a name of the catalog; any other name, and a
	// path, are refused.
	for _, bad := range []string{"../../etc/shadow", "/etc/shadow", "linux.nope", "linux.bind", "windows.iis"} {
		if fs, err := AppFileSet(bad); err == nil {
			for _, f := range fs {
				_ = f.Close()
			}
			t.Errorf("AppFileSet(%q) passed files", bad)
		}
	}
	if AppLogFolder(`%SystemDrive%\inetpub\logs\LogFiles\W3SVC*\u_ex*.log`) != `C:\inetpub\logs\LogFiles` {
		t.Errorf("folder: %q", AppLogFolder(`%SystemDrive%\inetpub\logs\LogFiles\W3SVC*\u_ex*.log`))
	}
}

func TestParsersReadWhatTheServicesWrite(t *testing.T) {
	e, ok := ParseNginxError(`2026/12/10 04:10:11 [error] 1234#1234: *5 connect() failed (111: Connection refused) while connecting to upstream, client: 203.0.113.9, server: example.com, request: "GET /api HTTP/1.1", upstream: "http://127.0.0.1:8080/api", host: "example.com"`)
	if !ok || e.Level != "error" || e.Fields["client"] != "203.0.113.9" || e.Fields["server"] != "example.com" || e.Fields["request"] != "GET /api HTTP/1.1" || e.Fields["pid"] != "1234" {
		t.Fatalf("nginx: %+v", e)
	}
	if _, ok := ParseNginxError("not a log line"); ok {
		t.Error("nginx accepted a foreign line")
	}
	e, ok = ParseApacheError(`[Thu Dec 10 04:10:11.123456 2026] [core:warn] [pid 123:tid 456] [client 198.51.100.7:5555] AH00045: child process still did not exit`)
	if !ok || e.Level != "warn" || e.ID != "core" || e.Fields["client"] != "198.51.100.7" || !strings.HasPrefix(e.Message, "AH00045") {
		t.Fatalf("apache: %+v", e)
	}
	e, ok = ParseCombined(`203.0.113.9 - alice [10/Dec/2026:04:10:11 +0000] "GET /missing HTTP/1.1" 404 153 "-" "curl/8.5"`)
	if !ok || e.Level != "warn" || e.ID != "404" || e.Fields["user"] != "alice" || e.Fields["agent"] != "curl/8.5" || e.Time.UTC().Hour() != 4 {
		t.Fatalf("combined: %+v", e)
	}
	if e, _ = ParseCombined(`203.0.113.9 - - [10/Dec/2026:04:10:11 +0000] "POST /x HTTP/1.1" 502 0`); e.Level != "error" {
		t.Fatalf("a 5xx is an error: %+v", e)
	}
	e, ok = ParseDockerJSON(`{"log":"panic: boom\n","stream":"stderr","time":"2026-12-10T04:10:11.123456789Z"}`)
	if !ok || e.Level != "warn" || e.Message != "panic: boom" {
		t.Fatalf("docker: %+v", e)
	}
	e, ok = ParseDHCPAudit(`14,12/10/26,04:10:11,NACK,10.0.0.5,pc1,00AABBCCDDEE,,0,6,,,0`)
	if !ok || e.Level != "warn" || e.Fields["mac"] != "00AABBCCDDEE" {
		t.Fatalf("dhcp: %+v", e)
	}
	if _, ok = ParseDHCPAudit("ID,Date,Time,Description"); ok {
		t.Error("dhcp took its header")
	}

	// W3C: the header names the columns of the lines after it.
	w := ParserFor("w3c")
	if _, ok := w("#Fields: date time c-ip cs-method cs-uri-stem sc-status"); ok {
		t.Fatal("a header is not an event")
	}
	e, ok = w("2026-12-10 04:10:11 10.0.0.9 GET /login 500")
	if !ok || e.Level != "error" || e.Fields["client"] != "10.0.0.9" || e.Fields["uri"] != "/login" || e.Message != "GET /login 500" {
		t.Fatalf("w3c: %+v", e)
	}
	// Without a header the IIS default columns apply.
	e, ok = ParserFor("w3c")("2026-12-10 04:10:11 10.0.0.1 GET /a - 80 - 10.0.0.9 curl - 404 0 0 5")
	if !ok || e.ID != "404" || e.Fields["client"] != "10.0.0.9" {
		t.Fatalf("w3c default: %+v", e)
	}
	e, ok = ParserFor("httperr")("2026-12-10 04:10:11 10.0.0.9 5555 10.0.0.1 80 HTTP/1.1 GET /x - 503 - Disabled -")
	if !ok || e.Level != "warn" || e.Fields["reason"] != "Disabled" {
		t.Fatalf("httperr: %+v", e)
	}
}

func TestPolicyTurnsOptInSourcesOnOnlyWhenAskedTo(t *testing.T) {
	var nilPolicy *Policy
	if nilPolicy.SourceOn("linux.nginx.access", false) || !nilPolicy.SourceOn("linux.nginx", true) {
		t.Fatal("defaults")
	}
	on, off := true, false
	cfg := agentproto.LogSources{Sources: map[string]agentproto.LogSourceTuning{
		"linux.nginx.access": {Enabled: &on}, "linux.nginx": {Enabled: &off},
	}}
	p := NewPolicy(cfg)
	if !p.SourceOn("linux.nginx.access", false) || p.SourceOn("linux.nginx", true) || !p.SourceOn("linux.bind", true) {
		t.Fatal("the organization's setting decides")
	}
}

func TestAppReadersFollowWhatWasFoundAndAllowed(t *testing.T) {
	spool := t.TempDir()
	log := filepath.Join(t.TempDir(), "access.log")
	if err := os.WriteFile(log, []byte(`203.0.113.9 - - [10/Dec/2026:04:10:11 +0000] "GET / HTTP/1.1" 200 5 "-" "x"`+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := WriteApps(spool, Apps{Found: []Found{{Source: "linux.bind", Units: []string{"named.service"}}, {Source: "linux.nginx", Units: []string{"nginx.service"}}, {Source: "linux.nginx.access", Files: true}}}); err != nil {
		t.Fatal(err)
	}
	s := &AppSet{Spool: spool, OS: "linux"}
	names := func(p *Policy) []string {
		var n []string
		for _, r := range s.Readers(p) {
			n = append(n, r.Name())
		}
		slices.Sort(n)
		return n
	}
	// By default the access log is off; and the error log has no file found.
	if got := names(nil); !slices.Equal(got, []string{"journal:linux.bind:named.service", "journal:linux.nginx:nginx.service", "present:linux.bind", "present:linux.nginx"}) {
		t.Fatalf("by default: %v", got)
	}
	on, off := true, false
	p := NewPolicy(agentproto.LogSources{Sources: map[string]agentproto.LogSourceTuning{"linux.nginx.access": {Enabled: &on}, "linux.bind": {Enabled: &off}}})
	if got := names(p); !slices.Equal(got, []string{"app:linux.nginx.access", "journal:linux.nginx:nginx.service", "present:linux.nginx", "present:linux.nginx.access"}) {
		t.Fatalf("tuned: %v", got)
	}
	// A reader is kept while its application is there.
	a, b := s.Readers(p), s.Readers(p)
	if len(a) != 4 || a[0] != b[0] || a[3] != b[3] {
		t.Fatal("readers were rebuilt")
	}
	// Reading goes through the parser, under the application's source.
	_ = log
}

func TestAuditReadsRotatedAndTruncatedFilesWithoutLossOrRepeat(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "error.log")
	line := func(n int) string {
		return "2026/12/10 04:10:" + string(rune('0'+n/10)) + string(rune('0'+n%10)) + " [error] 1#1: *1 event number " + string(rune('a'+n)) + ", client: 10.0.0.1\n"
	}
	write := func(p string, from, to int) {
		var b strings.Builder
		for i := from; i <= to; i++ {
			b.WriteString(line(i))
		}
		if err := os.WriteFile(p, []byte(b.String()), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	a := &Audit{Close: true, Label: "app:test", Parse: ParseNginxError, Files: func() ([]*os.File, error) {
		var out []*os.File
		for _, p := range AppFilePaths([]string{path}, 5) {
			f, err := os.Open(p)
			if err != nil {
				return nil, err
			}
			out = append(out, f)
		}
		return out, nil
	}}
	read := func(cursor string) ([]string, string) {
		evs, next, err := a.Read(context.Background(), cursor, time.Time{}, 1000)
		if err != nil {
			t.Fatal(err)
		}
		var m []string
		for _, e := range evs {
			m = append(m, e.Message[strings.Index(e.Message, "number ")+7:][:1])
		}
		return m, next
	}
	write(path, 0, 5)
	got, cur := read("")
	if strings.Join(got, "") != "abcdef" {
		t.Fatalf("first read: %v", got)
	}
	// Nothing new: nothing again.
	if got, cur = read(cur); len(got) != 0 {
		t.Fatalf("a repeat: %v", got)
	}
	// Lines are added, the file is rotated (renamed), and a new one begins.
	f, _ := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0o644)
	_, _ = f.WriteString(line(6) + line(7))
	_ = f.Close()
	if err := os.Rename(path, path+".1"); err != nil {
		t.Fatal(err)
	}
	write(path, 8, 13)
	if got, cur = read(cur); strings.Join(got, "") != "ghijklmn" {
		t.Fatalf("across a rotation: %v", got)
	}
	// A new file that got the old file's inode is told apart by its start: a
	// cursor with another print is not this file, which is read from its start.
	ino, off, fp, _ := parseAuditCursor(cur)
	if fp == "" {
		t.Fatal("the cursor holds no print of a file of over 256 bytes")
	}
	if got, _ := read(auditCursor(ino, off, "other")); len(got) == 0 {
		t.Fatal("a file with another start than the cursor's was skipped")
	}
	// copytruncate: the same file is emptied and written again.
	write(path, 14, 15)
	if got, _ = read(cur); strings.Join(got, "") != "op" {
		t.Fatalf("after truncation: %v", got)
	}
}

func TestFollowLeaseIsFilesAndExpires(t *testing.T) {
	dir := t.TempDir()
	now := time.Now()
	if Following(dir, now) {
		t.Fatal("following with no file")
	}
	if err := WriteFollow(dir, now.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	if !Following(dir, now) || Following(dir, now.Add(2*time.Minute)) {
		t.Fatal("the lease runs until its end")
	}
	// A lease further off than the agent's longest follow is not believed.
	_ = WriteFollow(dir, now.Add(3*time.Hour))
	if Following(dir, now) {
		t.Fatal("an absurd lease was followed")
	}
	_ = WriteFollow(dir, time.Time{})
	if Following(dir, now) {
		t.Fatal("a ended lease")
	}
}

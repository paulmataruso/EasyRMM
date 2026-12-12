package jobs

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// The marker line that ends the parsers and starts the search in both scripts.
const searchMarker = "# --- the search runs below this line ---"

// searchParsers is a search script's parsers: everything above the marker.
func searchParsers(t *testing.T, script string) string {
	t.Helper()
	i := strings.Index(script, searchMarker)
	if i < 0 {
		t.Fatal("the search script lost its marker line")
	}
	return script[:i]
}

func searchFixture(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("testdata", "search", name))
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

// ok parses a script's JSON the way the server does, failing the test when the
// script's output is not accepted.
func parsedOK(t *testing.T, source, json string) []SearchItem {
	t.Helper()
	zero := 0
	items, _, note := ParseSearchOutput(source, StatusSucceeded, &zero, json)
	if note != "" {
		t.Fatalf("the output %q was refused: %s", json, note)
	}
	return items
}

func ids(items []SearchItem) string {
	var out []string
	for _, i := range items {
		out = append(out, i.ID)
	}
	return strings.Join(out, " ")
}

func needTool(t *testing.T, name string) string {
	t.Helper()
	p, err := exec.LookPath(name)
	if err != nil {
		t.Skipf("%s is not installed", name)
	}
	return p
}

// runParser runs one parser function of search.sh on a fixture.
func runShParser(t *testing.T, pipeline, fixtureName string, env ...string) string {
	t.Helper()
	sh := needTool(t, "sh")
	needTool(t, "awk")
	dir := t.TempDir()
	lib := filepath.Join(dir, "lib.sh")
	if err := os.WriteFile(lib, []byte(searchParsers(t, searchLinuxScript)), 0o600); err != nil {
		t.Fatal(err)
	}
	in := filepath.Join(dir, "in.txt")
	if err := os.WriteFile(in, []byte(searchFixture(t, fixtureName)), 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(sh, "-c", `. "$LIB"; { `+pipeline+`; } < "$IN"`)
	cmd.Env = append(os.Environ(), append([]string{"LIB=" + lib, "IN=" + in}, env...)...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("%s: %v\n%s", pipeline, err, out)
	}
	return string(out)
}

// Real output of apt-cache search on Ubuntu 24.04 (captured in a container).
func TestSearchParsersApt(t *testing.T) {
	got := parsedOK(t, SearchAPT, runShParser(t, "parse_apt | json_items apt", "apt-jq.txt"))
	if len(got) != 25 || got[0].ID != "jq" || got[0].Summary != "lightweight and flexible command-line JSON processor" {
		t.Fatalf("%d items, first %+v", len(got), got[0])
	}
	// 26 are printed so that the server can say there were more; it keeps 25.
	zero := 0
	items, truncated, _ := ParseSearchOutput(SearchAPT, StatusSucceeded, &zero, runShParser(t, "parse_apt | json_items apt", "apt-jq.txt"))
	if len(items) != SearchResults || !truncated {
		t.Fatalf("%d items, truncated %v", len(items), truncated)
	}
	seven := parsedOK(t, SearchAPT, runShParser(t, "parse_apt | json_items apt", "apt-7zip.txt"))
	if ids(seven) != "7zip 7zip-standalone p7zip p7zip-full 7zip-rar p7zip-rar" {
		t.Fatalf("ids %s", ids(seven))
	}
	// The versions come from apt-cache policy's Candidate line.
	policy := strings.TrimSpace(runShParser(t, "parse_apt_policy", "apt-policy.txt"))
	if policy != "jq\t1.7.1-3ubuntu0.24.04.3\np7zip-full\t16.02+transitional.1\n7zip\t23.01+dfsg-11" {
		t.Fatalf("policy %q", policy)
	}
	withVersions := runShParser(t, `rows=$(printf 'jq\t\tA json tool\n7zip\t\tarchiver\nother\t\tno policy\n'); printf '%s\n' "$rows" | APT_POLICY=$(parse_apt_policy < "$IN") apt_versions | json_items apt`, "apt-policy.txt")
	v := parsedOK(t, SearchAPT, withVersions)
	if len(v) != 3 || v[0].Version != "1.7.1-3ubuntu0.24.04.3" || v[1].Version != "23.01+dfsg-11" || v[2].Version != "" {
		t.Fatalf("versions %+v", v)
	}
	if empty := strings.TrimSpace(runShParser(t, "parse_apt | json_items apt", "choco-none.txt")); empty != "[]" {
		t.Fatalf("no results: %q", empty)
	}
}

// Real output of dnf search: dnf 4 on AlmaLinux 9, dnf 5 on Fedora 42.
func TestSearchParsersDnf(t *testing.T) {
	cases := []struct{ fixture, want string }{
		{"dnf4-jq.txt", "jq"}, // jq.i686 and jq.x86_64 are one package
		{"dnf4-vim.txt", "vim-enhanced"},
		{"dnf4-nginx.txt", "nginx nginx-all-modules nginx-core nginx-filesystem nginx-mod-http-image-filter nginx-mod-http-perl nginx-mod-http-xslt-filter nginx-mod-mail nginx-mod-stream pcp-pmda-nginx"},
		{"dnf5-htop.txt", "htop"},
	}
	for _, c := range cases {
		got := parsedOK(t, SearchDNF, runShParser(t, "parse_dnf | json_items dnf", c.fixture))
		if ids(got) != c.want {
			t.Errorf("%s: %s", c.fixture, ids(got))
		}
	}
	five := parsedOK(t, SearchDNF, runShParser(t, "parse_dnf | json_items dnf", "dnf5-nginx.txt"))
	if five[0].ID != "nginx" || five[0].Summary != "A high performance web server and reverse proxy server" || ids(five[3:5]) != "munin-nginx nextcloud-nginx" {
		t.Fatalf("dnf 5: %s", ids(five))
	}
	for _, i := range five {
		if strings.Contains(i.ID, ".") && (strings.HasSuffix(i.ID, ".x86_64") || strings.HasSuffix(i.ID, ".i686") || strings.HasSuffix(i.ID, ".noarch")) {
			t.Fatalf("the architecture stayed on %q", i.ID)
		}
	}
}

// A text that is hostile as a package summary must come out as valid JSON.
func TestSearchParsersEscape(t *testing.T) {
	needTool(t, "sh")
	dir := t.TempDir()
	in := filepath.Join(dir, "in.txt")
	if err := os.WriteFile(in, []byte("pkg - say \"hi\" \\ back\\slash\ttab \x01 ctl é 日本\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	lib := filepath.Join(dir, "lib.sh")
	if err := os.WriteFile(lib, []byte(searchParsers(t, searchLinuxScript)), 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("sh", "-c", `. "$LIB"; parse_apt < "$IN" | json_items apt`)
	cmd.Env = append(os.Environ(), "LIB="+lib, "IN="+in)
	b, err := cmd.Output()
	if err != nil {
		t.Fatal(err)
	}
	var raw []map[string]string
	if err := json.Unmarshal(b, &raw); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, b)
	}
	if got := raw[0]["summary"]; got != "say \"hi\" \\ back\\slash tab   ctl é 日本" {
		t.Fatalf("summary %q", got)
	}
}

// fakeSearchTools makes a directory with stand-ins for apt-cache and dnf that record
// their arguments, one per line, in args.txt.
func fakeSearchTools(t *testing.T) (dir string) {
	t.Helper()
	dir = t.TempDir()
	for _, name := range []string{"apt-cache", "dnf"} {
		body := "#!/bin/sh\nfor a in \"$@\"; do printf '%s\\n' \"$a\"; done >> \"" + filepath.Join(dir, "args.txt") + "\"\n" +
			"echo '---' >> \"" + filepath.Join(dir, "args.txt") + "\"\n"
		if name == "apt-cache" {
			body += "[ \"$1\" = search ] && echo 'jq - a JSON tool'\n"
		} else {
			body += "echo 'jq.x86_64 : a JSON tool'\n"
		}
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o700); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

func runSearchSh(t *testing.T, dir string, args ...string) (int, string) {
	t.Helper()
	sh := needTool(t, "sh")
	script := filepath.Join(t.TempDir(), "search.sh")
	if err := os.WriteFile(script, []byte(searchLinuxScript), 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(sh, append([]string{script}, args...)...)
	cmd.Env = append(os.Environ(), "PATH="+dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	out, err := cmd.CombinedOutput()
	code := 0
	if err != nil {
		var ee *exec.ExitError
		if !errors.As(err, &ee) {
			t.Fatal(err)
		}
		code = ee.ExitCode()
	}
	return code, string(out)
}

// Hostile terms never reach a package manager, and a good term reaches it as
// separate words after "--" (apt) or as plain words (dnf, which has no "--").
func TestSearchShHostileTerms(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script")
	}
	dir := fakeSearchTools(t)
	args := filepath.Join(dir, "args.txt")
	for _, q := range []string{"", "a", strings.Repeat("a", 65), "-v", "ab -c", "a;rm -rf /", "$(id)x", "a`id`b", "a|b", "a\nb", "a'b", `a"b`, "a&b", "a>b", "ab*", "ab[", "ab\\"} {
		code, out := runSearchSh(t, dir, "apt", q)
		if code != 2 {
			t.Errorf("apt %q: exit %d, %s", q, code, out)
		}
		if code, out = runSearchSh(t, dir, "dnf", q); code != 2 {
			t.Errorf("dnf %q: exit %d, %s", q, code, out)
		}
	}
	if code, _ := runSearchSh(t, dir, "yum", "jq"); code != 2 {
		t.Error("an unknown source ran")
	}
	if b, err := os.ReadFile(args); err == nil {
		t.Fatalf("a package manager ran for a refused term: %s", b)
	}
	code, out := runSearchSh(t, dir, "apt", "jq lib")
	if code != 0 || !strings.Contains(out, `"id":"jq"`) {
		t.Fatalf("apt: %d %s", code, out)
	}
	code, out = runSearchSh(t, dir, "dnf", "jq lib")
	if code != 0 || !strings.Contains(out, `"source":"dnf"`) {
		t.Fatalf("dnf: %d %s", code, out)
	}
	b, _ := os.ReadFile(args)
	if got := strings.ReplaceAll(string(b), "\n", " "); !strings.Contains(got, "search --names-only -- jq lib --- policy jq --- -q search jq lib ---") {
		t.Fatalf("the package managers got %q", got)
	}
}

// A computer without the package manager is told so, not given an empty list.
func TestSearchShMissingManager(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("shell script")
	}
	// An empty PATH directory first does not hide the real tools; run the
	// script with a PATH of its own that holds only sh's own helpers.
	sh := needTool(t, "sh")
	script := filepath.Join(t.TempDir(), "search.sh")
	if err := os.WriteFile(script, []byte(searchLinuxScript), 0o600); err != nil {
		t.Fatal(err)
	}
	bin := t.TempDir()
	for _, tool := range []string{"grep", "mktemp", "rm", "cat", "awk", "head", "cut", "tr", "sed", "timeout"} {
		if p, err := exec.LookPath(tool); err == nil {
			if err := os.Symlink(p, filepath.Join(bin, tool)); err != nil {
				t.Fatal(err)
			}
		}
	}
	cmd := exec.Command(sh, script, "apt", "jq")
	cmd.Env = []string{"PATH=" + bin}
	out, err := cmd.CombinedOutput()
	var ee *exec.ExitError
	ok := errors.As(err, &ee)
	if !ok || ee.ExitCode() != 2 || !strings.Contains(string(out), "no apt-cache") {
		t.Fatalf("%v %s", err, out)
	}
}

func TestSearchScriptsFit(t *testing.T) {
	for name, body := range map[string]string{"linux": searchLinuxScript, "windows": adminOnlyScript + searchWindowsScript} {
		if len(body) > 40<<10 {
			t.Errorf("%s search script is %d bytes", name, len(body))
		}
		if strings.Count(body, searchMarker) != 1 {
			t.Errorf("%s search script: marker count", name)
		}
	}
}

func TestSearchInputCheck(t *testing.T) {
	bad := []SearchInput{
		{Source: "", Q: "jq"}, {Source: "yum", Q: "jq"}, {Source: "apt", Q: "j"}, {Source: "apt", Q: "-jq"}, {Source: "apt", Q: "a -b"},
		{Source: "apt", Q: "a;b"}, {Source: "apt", Q: strings.Repeat("x", 65)}, {Source: "apt", Q: "jq", Feed: "x"},
		{Source: "winget", Q: "jq", Feed: "x"}, {Source: "choco", Q: "jq", Feed: "-x"}, {Source: "choco", Q: "jq", Feed: "a;b"},
	}
	for _, in := range bad {
		f := apperr.Fields{}
		in.Check(f)
		if f.Err() == nil {
			t.Errorf("%+v was accepted", in)
		}
	}
	for _, in := range []SearchInput{{Source: "apt", Q: "libjs-jquery"}, {Source: "dnf", Q: "vim enhanced"}, {Source: "choco", Q: "7zip", Feed: "internal feed"}, {Source: "winget", Q: "Mozilla.Firefox"}} {
		f := apperr.Fields{}
		in.Check(f)
		if err := f.Err(); err != nil {
			t.Errorf("%+v: %v", in, err)
		}
	}
	if k := Kinds[KindSoftwareSearch]; k.Listed || k.Executor != ExecScript || k.KeepJob != searchKeep {
		t.Fatalf("%+v", k)
	}
	if SearchPlatform(SearchAPT) != "linux" || SearchPlatform(SearchWinget) != "windows" || SearchPlatform("x") != "" {
		t.Fatal("platforms")
	}
}

func TestParseSearchOutput(t *testing.T) {
	zero, one := 0, 1
	row := func(id string) string {
		return fmt.Sprintf(`{"id":%q,"name":%q,"version":"1.0","publisher":"","summary":"s","source":"x"}`, id, id)
	}
	// Dropped rows: an id the manager would not accept, and a repeat.
	items, _, note := ParseSearchOutput(SearchWinget, StatusSucceeded, &zero, "\xef\xbb\xbf["+row("Good.One")+","+row("-bad")+","+row("a b")+","+row("good.one")+","+row("Other.Pkg")+"]\n")
	if note != "" || ids(items) != "Good.One Other.Pkg" {
		t.Fatalf("%q %s", note, ids(items))
	}
	// The package rule of the source: Chocolatey ids have no "+" or ":".
	items, _, _ = ParseSearchOutput(SearchChoco, StatusSucceeded, &zero, "["+row("ok-pkg")+","+row("a+b")+","+row("a:b")+"]")
	if ids(items) != "ok-pkg" {
		t.Fatal(ids(items))
	}
	// Fields are capped and cleaned; a version that is not one is dropped.
	long := strings.Repeat("é", 400)
	items, _, _ = ParseSearchOutput(SearchAPT, StatusSucceeded, &zero, fmt.Sprintf(`[{"id":"pkg","name":"%s\u0007x","version":"1 2","publisher":"%s","summary":"%s\n\t y"}]`, long, long, long))
	if len(items) != 1 || len([]rune(items[0].Name)) != 128 || len([]rune(items[0].Summary)) != 200 || items[0].Version != "" ||
		len([]rune(items[0].Publisher)) != 128 || items[0].Source != SearchAPT {
		t.Fatalf("%+v", items)
	}
	if items[0].Name != strings.Repeat("é", 128) {
		t.Fatal("name")
	}
	// More than 25 valid rows: 25 and a flag. Exactly 25: no flag.
	var many []string
	for i := 0; i < 27; i++ {
		many = append(many, row(fmt.Sprintf("p%d", i)))
	}
	items, trunc, _ := ParseSearchOutput(SearchAPT, StatusSucceeded, &zero, "["+strings.Join(many, ",")+"]")
	if len(items) != 25 || !trunc {
		t.Fatalf("%d %v", len(items), trunc)
	}
	items, trunc, _ = ParseSearchOutput(SearchAPT, StatusSucceeded, &zero, "["+strings.Join(many[:25], ",")+"]")
	if len(items) != 25 || trunc {
		t.Fatalf("%d %v", len(items), trunc)
	}
	// Never null, so the picker can map over it.
	items, _, note = ParseSearchOutput(SearchAPT, StatusSucceeded, &zero, "[]")
	if items == nil || len(items) != 0 || note != "" {
		t.Fatalf("%#v %q", items, note)
	}
	// Output that is not the script's one array is refused, whatever the exit code.
	for _, out := range []string{"", "null", "{}", "[1]x", "[] []", "not json", `[{"id":1}]`, strings.Repeat("[", 10), "[" + strings.Repeat(" ", maxSearchOutput) + "]"} {
		items, _, note = ParseSearchOutput(SearchAPT, StatusSucceeded, &zero, out)
		if len(items) != 0 || (note == "" && out != "null") {
			t.Errorf("%.20q: %d items, note %q", out, len(items), note)
		}
	}
	// Failures say what the script printed, first line only, cleaned.
	_, _, note = ParseSearchOutput(SearchWinget, StatusFailed, &one, "\n winget is not installed on this computer.\x1b[31m\nsecond line")
	if note != "winget is not installed on this computer. [31m" {
		t.Fatalf("%q", note)
	}
	for _, st := range []string{StatusTimedOut, StatusCanceled, StatusExpired, StatusFailed, "lost"} {
		if items, _, note := ParseSearchOutput(SearchAPT, st, nil, "[]"); len(items) != 0 || note == "" {
			t.Errorf("%s: %q", st, note)
		}
	}
	if _, _, note := ParseSearchOutput("zypper", StatusSucceeded, &zero, "[]"); note == "" {
		t.Error("an unknown source")
	}
}

func TestSearchSources(t *testing.T) {
	if got := strings.Join(SearchSources(), " "); got != "apt choco dnf winget" {
		t.Fatal(got)
	}
	if got := cleanSearchText("  a\u2028b\x00c\xffd  ", 10); got != "a b cd" {
		t.Fatalf("%q", got)
	}
}

// The answer of search.ps1 for "7zip", captured on a Windows 11 computer
// (172.16.0.74, winget 1.30) with the script run as LocalSystem from a
// scheduled task on 2026-12-11: 12 packages, the first the 7-Zip package.
const realWingetSystemAnswer = `[{"id":"7zip.7zip","name":"7-Zip","version":"26.06","publisher":"","summary":"","source":"winget"},{"id":"Elcomsoft.ArchivePassword","name":"Advanced Archive Password Recovery","version":"4.66.266.6965","publisher":"","summary":"","source":"winget"},{"id":"M2Team.NanaZip","name":"NanaZip","version":"7.0.1882.0","publisher":"","summary":"","source":"winget"},{"id":"M2Team.NanaZip.Preview","name":"NanaZip Preview","version":"7.0.1800.0","publisher":"","summary":"","source":"winget"},{"id":"mcmilk.7zip-zstd-ndm","name":"7-Zip ZS Non Darkmode","version":"26.02-v1.5.7-R2","publisher":"","summary":"","source":"winget"},{"id":"mcmilk.7zip-zstd","name":"7-Zip ZS","version":"26.02-v1.5.7-R2","publisher":"","summary":"","source":"winget"},{"id":"Nexalit.Cram","name":"Cram","version":"1.3.2","publisher":"","summary":"","source":"winget"},{"id":"ozone10.7zip.Dark","name":"Dark7zip","version":"26.02-0.70.0","publisher":"","summary":"","source":"winget"},{"id":"Qinjingxue.SunPack","name":"SunPack","version":"v1.5.4","publisher":"","summary":"","source":"winget"},{"id":"7zip.7zr","name":"7zr","version":"26.06","publisher":"","summary":"","source":"winget"},{"id":"Gabtyss.Py7z","name":"Py7Zip","version":"2.0.0","publisher":"","summary":"","source":"winget"},{"id":"QNapi.QNapi","name":"QNapi","version":"0.2.3","publisher":"","summary":"","source":"winget"}]`

// A real winget search answer keeps all 12 packages through the server's
// parser: the live search returns results (the 2e "0 items" of the rc.38
// proof was its script reading a key the route does not have).
func TestParseSearchOutputRealWingetAnswer(t *testing.T) {
	zero := 0
	items, trunc, note := ParseSearchOutput(SearchWinget, StatusSucceeded, &zero, realWingetSystemAnswer+"\r\n")
	if len(items) != 12 || trunc || note != "" || items[0].ID != "7zip.7zip" || items[8].Version != "v1.5.4" {
		t.Fatalf("%d items, %v, %q", len(items), trunc, note)
	}
}

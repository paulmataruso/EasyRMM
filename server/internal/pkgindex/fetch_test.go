package pkgindex

import (
	"archive/zip"
	"bytes"
	"compress/gzip"
	"context"
	"database/sql"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/klauspost/compress/zstd"
	"github.com/ulikunitz/xz"
)

// testFetcher reaches only the test server, over plain HTTP.
func testFetcher(srv *httptest.Server) *fetcher {
	return &fetcher{
		version: "test",
		client: func() (*http.Client, error) {
			// Like the policy client: redirects are the fetcher's to follow.
			c := *srv.Client()
			c.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
			return &c, nil
		},
		hostOK: func(h string) bool { return h == "127.0.0.1" },
	}
}

func gz(t *testing.T, s string) []byte {
	t.Helper()
	var b bytes.Buffer
	w := gzip.NewWriter(&b)
	_, _ = w.Write([]byte(s))
	_ = w.Close()
	return b.Bytes()
}

func zst(t *testing.T, s string) []byte {
	t.Helper()
	var b bytes.Buffer
	w, err := zstd.NewWriter(&b)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = w.Write([]byte(s))
	_ = w.Close()
	return b.Bytes()
}

func xzb(t *testing.T, s string) []byte {
	t.Helper()
	var b bytes.Buffer
	w, err := xz.NewWriter(&b)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = w.Write([]byte(s))
	_ = w.Close()
	return b.Bytes()
}

// wingetMSIX builds a source2.msix with the given packages and format version.
func wingetMSIX(t *testing.T, major string, pkgs [][4]string) []byte {
	t.Helper()
	path := filepath.Join(t.TempDir(), "index.db")
	db, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	for _, s := range []string{
		`CREATE TABLE metadata (name TEXT PRIMARY KEY NOT NULL, value TEXT NOT NULL) WITHOUT ROWID`,
		`CREATE TABLE packages (rowid INTEGER PRIMARY KEY, id TEXT NOT NULL, name TEXT NOT NULL, moniker TEXT, latest_version TEXT NOT NULL)`,
	} {
		if _, err := db.Exec(s); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := db.Exec(`INSERT INTO metadata VALUES ('majorVersion', ?)`, major); err != nil {
		t.Fatal(err)
	}
	for _, p := range pkgs {
		if _, err := db.Exec(`INSERT INTO packages (id, name, moniker, latest_version) VALUES (?, ?, NULLIF(?, ''), ?)`, p[0], p[1], p[2], p[3]); err != nil {
			t.Fatal(err)
		}
	}
	_ = db.Close()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	var b bytes.Buffer
	zw := zip.NewWriter(&b)
	w, _ := zw.Create("AppxManifest.xml")
	_, _ = w.Write([]byte("<Package/>"))
	w, _ = zw.Create("Public/index.db")
	_, _ = w.Write(raw)
	_ = zw.Close()
	return b.Bytes()
}

func TestWingetFetch(t *testing.T) {
	msix := wingetMSIX(t, "2", [][4]string{
		{"Microsoft.VisualStudioCode", "Visual Studio Code", "vscode", "1.99.0"},
		{"7zip.7zip", "7-Zip", "", "24.09"},
		{"Bad\x00Id", "x", "", "1"},
	})
	var hits atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		if r.Header.Get("If-None-Match") == `"v1"` {
			w.WriteHeader(http.StatusNotModified)
			return
		}
		w.Header().Set("ETag", `"v1"`)
		_, _ = w.Write(msix)
	}))
	defer srv.Close()
	f := testFetcher(srv)
	rows, val, err := f.fetchWingetFrom(context.Background(), srv.URL+"/source2.msix", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 3 || val["etag"] != `"v1"` {
		t.Fatalf("rows=%d validators=%v", len(rows), val)
	}
	byID := map[string]Row{}
	for _, r := range rows {
		byID[r.ID] = r
	}
	if r := byID["Microsoft.VisualStudioCode"]; r.Name != "Visual Studio Code" || r.Version != "1.99.0" || r.Extra != "vscode" {
		t.Fatalf("row = %+v", r)
	}
	if _, ok := byID["Bad Id"]; !ok {
		t.Fatalf("control characters must become spaces: %v", byID)
	}
	if _, _, err := f.fetchWingetFrom(context.Background(), srv.URL+"/source2.msix", `"v1"`); !errors.Is(err, errNotModified) {
		t.Fatalf("err = %v, want not modified", err)
	}
}

func TestWingetFormatRefused(t *testing.T) {
	msix := wingetMSIX(t, "1", [][4]string{{"a.b", "AB", "", "1"}})
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(msix) }))
	defer srv.Close()
	if _, _, err := testFetcher(srv).fetchWingetFrom(context.Background(), srv.URL+"/s", ""); err == nil || !strings.Contains(err.Error(), "format") {
		t.Fatalf("err = %v", err)
	}
	// Not a zip at all.
	srv2 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte("hello")) }))
	defer srv2.Close()
	if _, _, err := testFetcher(srv2).fetchWingetFrom(context.Background(), srv2.URL+"/s", ""); err == nil {
		t.Fatal("a body that is not a package was accepted")
	}
}

func chocoPage(entries [][3]string, next string) string {
	var b strings.Builder
	b.WriteString(`<?xml version="1.0"?><feed xmlns="http://www.w3.org/2005/Atom" xmlns:d="http://schemas.microsoft.com/ado/2007/08/dataservices" xmlns:m="http://schemas.microsoft.com/ado/2007/08/dataservices/metadata">`)
	for _, e := range entries {
		fmt.Fprintf(&b, `<entry><title type="text">%s</title><summary type="text">%s</summary><author><name>Someone</name></author><m:properties><d:Version>%s</d:Version><d:Title>Title of %s</d:Title></m:properties></entry>`, e[0], e[1], e[2], e[0])
	}
	if next != "" {
		fmt.Fprintf(&b, `<link rel="next" href="%s" />`, strings.ReplaceAll(next, "&", "&amp;"))
	}
	b.WriteString(`</feed>`)
	return b.String()
}

func TestChocoPaging(t *testing.T) {
	chocoPageDelay = 0
	var srv *httptest.Server
	srv = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Query().Get("$skiptoken") {
		case "":
			_, _ = io.WriteString(w, chocoPage([][3]string{{"git", "Distributed VCS", "2.50.0"}, {"bad id", "x", "1"}}, srv.URL+"/p?$skiptoken=git&$x=1"))
		case "git":
			_, _ = io.WriteString(w, chocoPage([][3]string{{"nodejs", "JS runtime", "24.0.0"}}, ""))
		}
	}))
	defer srv.Close()
	rows, _, err := testFetcher(srv).fetchChocoFrom(context.Background(), srv.URL+"/p")
	if err != nil {
		t.Fatal(err)
	}
	if len(rows) != 2 || rows[0].ID != "git" || rows[1].ID != "nodejs" || rows[0].Name != "Title of git" || rows[1].Version != "24.0.0" {
		t.Fatalf("rows = %+v (an ID that is not a package ID must be dropped)", rows)
	}
}

func TestChocoEmptyAndBroken(t *testing.T) {
	chocoPageDelay = 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/empty" {
			_, _ = io.WriteString(w, chocoPage(nil, ""))
			return
		}
		_, _ = io.WriteString(w, "<not xml")
	}))
	defer srv.Close()
	f := testFetcher(srv)
	if _, _, err := f.fetchChocoFrom(context.Background(), srv.URL+"/empty"); err == nil {
		t.Fatal("an empty feed was accepted")
	}
	if _, _, err := f.fetchChocoFrom(context.Background(), srv.URL+"/broken"); err == nil {
		t.Fatal("a broken feed was accepted")
	}
}

const aptFixture = `Package: curl
Architecture: amd64
Version: 8.5.0-2ubuntu10
Description: command line tool for transferring data with URL syntax
 curl is a client to get files from servers.

Package: Bad_Name
Version: 1

Package: git
Version: 1:2.43.0-1ubuntu7
Description: fast, scalable, distributed revision control system
 Git is popular.

`

func TestParseApt(t *testing.T) {
	m := map[string]Row{}
	if err := parseAptPackages(strings.NewReader(aptFixture), m); err != nil {
		t.Fatal(err)
	}
	if len(m) != 2 || m["curl"].Version != "8.5.0-2ubuntu10" || !strings.HasPrefix(m["git"].Summary, "fast, scalable") {
		t.Fatalf("rows = %+v", m)
	}
}

func TestFetchAptChangeDetection(t *testing.T) {
	var asked []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		asked = append(asked, r.Header.Get("If-None-Match"))
		if r.Header.Get("If-None-Match") == `"same"` {
			w.WriteHeader(http.StatusNotModified)
			return
		}
		w.Header().Set("ETag", `"same"`)
		_, _ = w.Write(gz(t, aptFixture))
	}))
	defer srv.Close()
	f := testFetcher(srv)
	u := srv.URL + "/dists/x/main/binary-amd64/Packages.gz"
	rows, val, err := f.fetchLists(context.Background(), []string{u}, nil, parseAptPackages)
	if err != nil || len(rows) != 2 || val[u] != `"same"` {
		t.Fatalf("rows=%d val=%v err=%v", len(rows), val, err)
	}
	if _, _, err := f.fetchLists(context.Background(), []string{u}, val, parseAptPackages); !errors.Is(err, errNotModified) {
		t.Fatalf("err = %v", err)
	}
	// One of two files changed: both are read, so no row of the unchanged one is lost.
	srv2 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/a.gz":
			if r.Header.Get("If-None-Match") == `"a1"` {
				w.WriteHeader(http.StatusNotModified)
				return
			}
			w.Header().Set("ETag", `"a1"`)
			_, _ = w.Write(gz(t, "Package: alpha\nVersion: 1\n\n"))
		case "/b.gz":
			w.Header().Set("ETag", `"b2"`)
			_, _ = w.Write(gz(t, "Package: beta\nVersion: 2\n\n"))
		}
	}))
	defer srv2.Close()
	a, b := srv2.URL+"/a.gz", srv2.URL+"/b.gz"
	rows, val, err = testFetcher(srv2).fetchLists(context.Background(), []string{a, b}, map[string]string{a: `"a1"`, b: `"b1"`}, parseAptPackages)
	if err != nil || len(rows) != 2 || val[a] != `"a1"` || val[b] != `"b2"` {
		t.Fatalf("rows = %+v val = %v err = %v", rows, val, err)
	}
}

func TestAptFilesAndReleases(t *testing.T) {
	if got := aptFiles("ubuntu:24.04"); len(got) != 4 || !strings.HasSuffix(got[0], "/noble/main/binary-amd64/Packages.gz") || !strings.Contains(got[2], "noble-updates") {
		t.Fatalf("ubuntu files = %v", got)
	}
	if got := aptFiles("debian:12"); len(got) != 1 || !strings.Contains(got[0], "/bookworm/main/") {
		t.Fatalf("debian files = %v", got)
	}
	if aptFiles("ubuntu:18.04") != nil || aptFiles("arch:1") != nil {
		t.Fatal("a release the index does not cover has files")
	}
	for _, c := range []struct{ src, id, ver, want string }{
		{SourceWinget, "", "", "all"}, {SourceChoco, "x", "y", "all"},
		{SourceApt, "ubuntu", "24.04", "ubuntu:24.04"}, {SourceApt, "debian", "12", "debian:12"},
		{SourceDnf, "fedora", "43", "fedora:43"}, {SourceDnf, "almalinux", "9.4", "almalinux:9"}, {SourceDnf, "rocky", "10.0", "rocky:10"},
	} {
		if got, ok := ReleaseFor(c.src, c.id, c.ver); !ok || got != c.want {
			t.Errorf("ReleaseFor(%s,%s,%s) = %q %v, want %q", c.src, c.id, c.ver, got, ok, c.want)
		}
	}
	for _, c := range [][3]string{{SourceApt, "ubuntu", "17.10"}, {SourceApt, "alpine", "3.20"}, {SourceDnf, "rhel", "9.4"}, {SourceDnf, "fedora", "../x"}, {"zypper", "a", "1"}} {
		if got, ok := ReleaseFor(c[0], c[1], c[2]); ok {
			t.Errorf("ReleaseFor(%v) = %q, want not covered", c, got)
		}
	}
	if SourceOf("ubuntu") != SourceApt || SourceOf("rocky") != SourceDnf || SourceOf("arch") != "" {
		t.Fatal("SourceOf")
	}
}

const primaryFixture = `<?xml version="1.0"?>
<metadata xmlns="http://linux.duke.edu/metadata/common" packages="3">
<package type="rpm"><name>htop</name><arch>x86_64</arch><version epoch="0" ver="3.3.0" rel="1.fc43"/><summary>Interactive process viewer</summary></package>
<package type="rpm"><name>htop</name><arch>i686</arch><version epoch="0" ver="3.0.0" rel="1"/><summary>old</summary></package>
<package type="rpm"><name>tree</name><arch>noarch</arch><version epoch="0" ver="2.1" rel="1"/><summary>Tree</summary></package>
</metadata>`

func TestParseRPMPrimary(t *testing.T) {
	m := map[string]Row{}
	if err := parseRPMPrimary(strings.NewReader(primaryFixture), m); err != nil {
		t.Fatal(err)
	}
	if len(m) != 2 || m["htop"].Version != "3.3.0-1.fc43" || m["htop"].Summary != "Interactive process viewer" || m["tree"].Version != "2.1-1" {
		t.Fatalf("rows = %+v", m)
	}
	if err := parseRPMPrimary(strings.NewReader("<metadata><package"), map[string]Row{}); err == nil {
		t.Fatal("broken XML accepted")
	}
}

func TestDNFRepos(t *testing.T) {
	if r := dnfRepos("fedora:43"); len(r) != 2 || !strings.Contains(r[1], "/updates/43/") {
		t.Fatalf("fedora = %v", r)
	}
	if r := dnfRepos("almalinux:9"); len(r) != 3 || !strings.Contains(r[2], "/epel/9/") {
		t.Fatalf("alma = %v", r)
	}
	if dnfRepos("rocky:x") != nil || dnfRepos("rhel:9") != nil || dnfRepos("fedora") != nil {
		t.Fatal("a release the index does not cover has repositories")
	}
	for _, u := range append(append(dnfRepos("fedora:43"), dnfRepos("rocky:9")...), aptFiles("ubuntu:24.04")...) {
		if !strings.HasPrefix(u, "https://") || !Hosts[strings.Split(strings.TrimPrefix(u, "https://"), "/")[0]] {
			t.Errorf("%s is not on the fixed host list", u)
		}
	}
}

func repomdFor(href, sum string) string {
	return fmt.Sprintf(`<repomd><data type="filelists"><checksum type="sha256">x</checksum><location href="repodata/f.xml.gz"/></data><data type="primary"><checksum type="sha256">%s</checksum><location href="%s"/></data></repomd>`, sum, href)
}

// fetchDnf is driven through a release whose repositories are the test
// server's: dnfRepos is not used, so the fetch is exercised by a stand-in.
func TestFetchDNFCompressionsAndChange(t *testing.T) {
	for name, body := range map[string][]byte{
		"primary.xml.gz":  gz(t, primaryFixture),
		"primary.xml.zst": zst(t, primaryFixture),
		"primary.xml.xz":  xzb(t, primaryFixture),
	} {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if strings.HasSuffix(r.URL.Path, "repomd.xml") {
				_, _ = io.WriteString(w, repomdFor("repodata/"+name, "sum-"+name))
				return
			}
			_, _ = w.Write(body)
		}))
		f := testFetcher(srv)
		rows, val, err := f.fetchRPMRepos(context.Background(), []string{srv.URL + "/r/"}, nil)
		if err != nil || len(rows) != 2 || val[srv.URL+"/r/"] != "sum-"+name {
			t.Fatalf("%s: rows=%d val=%v err=%v", name, len(rows), val, err)
		}
		if _, _, err := f.fetchRPMRepos(context.Background(), []string{srv.URL + "/r/"}, val); !errors.Is(err, errNotModified) {
			t.Fatalf("%s: unchanged repository was fetched again: %v", name, err)
		}
		srv.Close()
	}
}

func TestPrimaryOfRefusesBadLocations(t *testing.T) {
	for _, href := range []string{"../../etc/passwd", "/abs/primary.xml.gz", "https://evil.example/p.xml.gz", ""} {
		if _, _, err := primaryOf(strings.NewReader(repomdFor(href, "s"))); err == nil {
			t.Errorf("href %q accepted", href)
		}
	}
	if _, _, err := primaryOf(strings.NewReader(`<repomd></repomd>`)); err == nil {
		t.Error("a repomd without primary accepted")
	}
}

func TestHostListAndRedirects(t *testing.T) {
	other := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = io.WriteString(w, "secret") }))
	defer other.Close()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/ok":
			http.Redirect(w, r, "/final", http.StatusFound)
		case "/final":
			_, _ = io.WriteString(w, "fine")
		case "/out":
			http.Redirect(w, r, "http://localhost:"+strings.Split(other.URL, ":")[2]+"/", http.StatusFound)
		case "/loop":
			http.Redirect(w, r, "/loop", http.StatusFound)
		}
	}))
	defer srv.Close()
	f := testFetcher(srv)
	resp, err := f.get(context.Background(), srv.URL+"/ok", "")
	if err != nil {
		t.Fatal(err)
	}
	b, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if string(b) != "fine" {
		t.Fatalf("body = %q", b)
	}
	out, err := f.get(context.Background(), srv.URL+"/out", "")
	closeBody(out)
	if err == nil || !strings.Contains(err.Error(), "fixed list") {
		t.Fatalf("a redirect to another host was followed: %v", err)
	}
	loop, err := f.get(context.Background(), srv.URL+"/loop", "")
	closeBody(loop)
	if err == nil {
		t.Fatal("a redirect loop was followed")
	}
	// The production list: https only, no port, listed hosts only.
	prod := &fetcher{}
	for _, c := range []struct {
		raw string
		ok  bool
	}{
		{"https://cdn.winget.microsoft.com/cache/source2.msix", true},
		{"http://cdn.winget.microsoft.com/cache/source2.msix", false},
		{"https://cdn.winget.microsoft.com:8443/x", false},
		{"https://evil.example/x", false},
		{"https://community.chocolatey.org.evil.example/x", false},
	} {
		got, err := prod.get(context.Background(), c.raw, "")
		closeBody(got)
		if (err == nil || !strings.Contains(err.Error(), "fixed list")) != c.ok {
			// A listed host fails on the network in a test, which is fine: only the list is checked.
			if c.ok && err != nil && strings.Contains(err.Error(), "fixed list") {
				t.Errorf("%s refused by the list", c.raw)
			} else if !c.ok {
				t.Errorf("%s was not refused by the list: %v", c.raw, err)
			}
		}
	}
}

func TestLimits(t *testing.T) {
	l := &limited{r: strings.NewReader(strings.Repeat("a", 100)), n: 10}
	if _, err := io.ReadAll(l); !errors.Is(err, errTooBig) {
		t.Fatalf("err = %v", err)
	}
	if got := clip("a\x00b\n cé"+strings.Repeat("x", 400), 20); len(got) > 20 || strings.ContainsAny(got, "\x00\n") {
		t.Fatalf("clip = %q", got)
	}
	if got := clip(strings.Repeat("é", 10), 5); !strings.HasSuffix(got, "é") || len(got) != 4 {
		t.Fatalf("clip cut a character: %q", got)
	}
}

func TestDue(t *testing.T) {
	now := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)
	ago := func(d time.Duration) *time.Time {
		x := now.Add(-d)
		return &x
	}
	for _, c := range []struct {
		name  string
		st    State
		known bool
		want  bool
	}{
		{"never run", State{}, false, true},
		{"fresh", State{CheckedAt: ago(2 * time.Hour)}, true, false},
		{"a day old", State{CheckedAt: ago(25 * time.Hour)}, true, true},
		{"failed a moment ago", State{CheckedAt: ago(10 * time.Minute), Error: "x"}, true, false},
		{"failed an hour ago", State{CheckedAt: ago(61 * time.Minute), Error: "x"}, true, true},
	} {
		if got := due(c.st, c.known, now); got != c.want {
			t.Errorf("%s: due = %v", c.name, got)
		}
	}
}

// closeBody closes a response a test did not read.
func closeBody(resp *http.Response) {
	if resp != nil {
		_ = resp.Body.Close()
	}
}

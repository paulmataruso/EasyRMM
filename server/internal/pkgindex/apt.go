package pkgindex

import (
	"bufio"
	"context"
	"errors"
	"io"
	"regexp"
	"strings"
)

// aptSuites maps an OS release (os-release ID and VERSION_ID) to the suite
// whose Packages files hold what a computer of that release can install.
var aptSuites = map[string]string{
	"ubuntu:20.04": "focal", "ubuntu:22.04": "jammy", "ubuntu:24.04": "noble",
	"ubuntu:25.04": "plucky", "ubuntu:25.10": "questing", "ubuntu:26.04": "resolute",
	"debian:11": "bullseye", "debian:12": "bookworm", "debian:13": "trixie", "debian:14": "forky",
}

const (
	ubuntuDists = "https://archive.ubuntu.com/ubuntu/dists/"
	debianDists = "https://deb.debian.org/debian/dists/"
)

var aptName = regexp.MustCompile(`^[a-z0-9][a-z0-9+.-]{0,99}$`)

// aptFiles lists the Packages files of a release: main and universe of the
// suite and of its updates for Ubuntu, main of the suite for Debian. Only the
// amd64 lists are read: package names are the same on the other architectures.
func aptFiles(release string) []string {
	suite, ok := aptSuites[release]
	if !ok {
		return nil
	}
	if strings.HasPrefix(release, "ubuntu:") {
		var out []string
		for _, s := range []string{suite, suite + "-updates"} {
			for _, c := range []string{"main", "universe"} {
				out = append(out, ubuntuDists+s+"/"+c+"/binary-amd64/Packages.gz")
			}
		}
		return out
	}
	return []string{debianDists + suite + "/main/binary-amd64/Packages.gz"}
}

// parseAptPackages reads a Packages file: one row per package, the first line
// of the Description as the summary. A package listed again replaces the
// earlier row.
func parseAptPackages(r io.Reader, into map[string]Row) error {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 64<<10), 1<<20)
	var cur Row
	flush := func() {
		if cur.ID != "" {
			into[cur.ID] = cur
		}
		cur = Row{}
	}
	for sc.Scan() {
		line := sc.Text()
		switch {
		case line == "":
			flush()
		case line[0] == ' ' || line[0] == '\t':
			// A continuation of the field above.
		case strings.HasPrefix(line, "Package: "):
			if n := strings.TrimSpace(line[len("Package: "):]); aptName.MatchString(n) {
				cur.ID, cur.Name = n, n
			}
		case strings.HasPrefix(line, "Version: "):
			cur.Version = clip(line[len("Version: "):], 100)
		case strings.HasPrefix(line, "Description: "):
			cur.Summary = clip(line[len("Description: "):], 300)
		}
	}
	flush()
	return sc.Err()
}

// fetchApt reads the Packages files of a release. When none changed since the
// last run (every file's ETag matches) it reports errNotModified.
func (f *fetcher) fetchApt(ctx context.Context, release string, prev map[string]string) ([]Row, map[string]string, error) {
	files := aptFiles(release)
	if len(files) == 0 {
		return nil, nil, errors.New("this release is not one the index covers")
	}
	return f.fetchLists(ctx, files, prev, parseAptPackages)
}

// fetchLists downloads each file (conditionally, by the ETag kept for its URL),
// expands it and hands it to parse. When any file changed, the files that did
// not are read in full as well, so the index is rebuilt from complete lists;
// when none changed it reports errNotModified.
func (f *fetcher) fetchLists(ctx context.Context, files []string, prev map[string]string, parse func(io.Reader, map[string]Row) error) ([]Row, map[string]string, error) {
	rows := map[string]Row{}
	got := map[string]string{}
	var unchanged []string
	read := func(u, etag string) (bool, error) {
		resp, err := f.get(ctx, u, etag)
		if errors.Is(err, errNotModified) {
			return false, nil
		}
		if err != nil {
			return false, err
		}
		defer func() { _ = resp.Body.Close() }()
		z, err := decompress(u, &limited{r: resp.Body, n: maxDownload})
		if err != nil {
			return false, errors.New("a package list could not be expanded")
		}
		defer func() { _ = z.Close() }()
		if err := parse(z, rows); err != nil {
			return false, err
		}
		got[u] = resp.Header.Get("ETag")
		return true, nil
	}
	for _, u := range files {
		ok, err := read(u, prev[u])
		if err != nil {
			return nil, nil, err
		}
		if !ok {
			unchanged = append(unchanged, u)
		}
	}
	if len(unchanged) == len(files) {
		return nil, prev, errNotModified
	}
	for _, u := range unchanged {
		if _, err := read(u, ""); err != nil {
			return nil, nil, err
		}
	}
	if len(rows) == 0 {
		return nil, nil, errors.New("the package lists are empty")
	}
	if len(rows) > MaxRows {
		return nil, nil, errors.New("the package lists are larger than the limit")
	}
	out := make([]Row, 0, len(rows))
	for _, r := range rows {
		out = append(out, r)
	}
	return out, got, nil
}

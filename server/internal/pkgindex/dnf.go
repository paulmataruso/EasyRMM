package pkgindex

import (
	"context"
	"encoding/xml"
	"errors"
	"io"
	"regexp"
	"strings"
)

const (
	fedoraBase = "https://dl.fedoraproject.org/pub/"
	almaBase   = "https://repo.almalinux.org/almalinux/"
	rockyBase  = "https://dl.rockylinux.org/pub/rocky/"
)

var (
	dnfFamilies = map[string]bool{"fedora": true, "almalinux": true, "rocky": true}
	dnfMajor    = regexp.MustCompile(`^[0-9]{1,3}$`)
	rpmName     = regexp.MustCompile(`^[A-Za-z0-9_][A-Za-z0-9._+-]{0,99}$`)
)

// dnfRepos lists the repositories (base URLs ending in a slash) a computer of
// the release installs from: Fedora's release and updates; AlmaLinux's and
// Rocky's BaseOS and AppStream, and EPEL for both.
func dnfRepos(release string) []string {
	family, major, ok := strings.Cut(release, ":")
	if !ok || !dnfFamilies[family] || !dnfMajor.MatchString(major) {
		return nil
	}
	epel := fedoraBase + "epel/" + major + "/Everything/x86_64/"
	switch family {
	case "fedora":
		return []string{
			fedoraBase + "fedora/linux/releases/" + major + "/Everything/x86_64/os/",
			fedoraBase + "fedora/linux/updates/" + major + "/Everything/x86_64/",
		}
	case "almalinux":
		return []string{almaBase + major + "/BaseOS/x86_64/os/", almaBase + major + "/AppStream/x86_64/os/", epel}
	default:
		return []string{rockyBase + major + "/BaseOS/x86_64/os/", rockyBase + major + "/AppStream/x86_64/os/", epel}
	}
}

type repomd struct {
	Data []struct {
		Type     string `xml:"type,attr"`
		Checksum string `xml:"checksum"`
		Location struct {
			Href string `xml:"href,attr"`
		} `xml:"location"`
	} `xml:"data"`
}

// primaryOf reads a repomd.xml and gives the primary metadata's location and
// checksum.
func primaryOf(r io.Reader) (href, sum string, err error) {
	var m repomd
	if err := xml.NewDecoder(&limited{r: r, n: maxRepomd}).Decode(&m); err != nil {
		return "", "", errors.New("a repository's index is not readable")
	}
	for _, d := range m.Data {
		if d.Type == "primary" {
			href = strings.TrimSpace(d.Location.Href)
			if href == "" || strings.Contains(href, "..") || strings.HasPrefix(href, "/") || strings.Contains(href, "://") {
				return "", "", errors.New("a repository's index names a bad file")
			}
			return href, strings.TrimSpace(d.Checksum), nil
		}
	}
	return "", "", errors.New("a repository has no package list")
}

// parseRPMPrimary reads a repository's primary.xml: one row per package name
// for the architectures a 64-bit computer installs; a package listed again
// replaces the earlier row, so the repository listed last wins.
func parseRPMPrimary(r io.Reader, into map[string]Row) error {
	dec := xml.NewDecoder(r)
	for {
		tok, err := dec.Token()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return errors.New("a package list is not readable")
		}
		se, ok := tok.(xml.StartElement)
		if !ok || se.Name.Local != "package" {
			continue
		}
		var p struct {
			Name    string `xml:"name"`
			Arch    string `xml:"arch"`
			Summary string `xml:"summary"`
			Version struct {
				Ver string `xml:"ver,attr"`
				Rel string `xml:"rel,attr"`
			} `xml:"version"`
		}
		if err := dec.DecodeElement(&p, &se); err != nil {
			return errors.New("a package list is not readable")
		}
		if (p.Arch != "x86_64" && p.Arch != "noarch") || !rpmName.MatchString(p.Name) {
			continue
		}
		v := p.Version.Ver
		if p.Version.Rel != "" {
			v += "-" + p.Version.Rel
		}
		into[p.Name] = Row{ID: p.Name, Name: p.Name, Version: clip(v, 100), Summary: clip(p.Summary, 300)}
	}
}

// fetchDnf reads each repository's primary list. The checksum of that list is
// the validator: when every repository's is the one kept, nothing changed
// (errNotModified), and only repomd.xml was fetched.
func (f *fetcher) fetchDnf(ctx context.Context, release string, prev map[string]string) ([]Row, map[string]string, error) {
	repos := dnfRepos(release)
	if len(repos) == 0 {
		return nil, nil, errors.New("this release is not one the index covers")
	}
	return f.fetchRPMRepos(ctx, repos, prev)
}

// fetchRPMRepos reads the primary lists of repositories given by base URL.
func (f *fetcher) fetchRPMRepos(ctx context.Context, repos []string, prev map[string]string) ([]Row, map[string]string, error) {
	hrefs := make([]string, len(repos))
	got := map[string]string{}
	same := true
	for i, base := range repos {
		resp, err := f.get(ctx, base+"repodata/repomd.xml", "")
		if err != nil {
			return nil, nil, err
		}
		href, sum, err := primaryOf(resp.Body)
		_ = resp.Body.Close()
		if err != nil {
			return nil, nil, err
		}
		hrefs[i], got[base] = base+href, sum
		if sum == "" || prev[base] != sum {
			same = false
		}
	}
	if same && len(prev) == len(repos) {
		return nil, prev, errNotModified
	}
	rows := map[string]Row{}
	for _, u := range hrefs {
		resp, err := f.get(ctx, u, "")
		if err != nil {
			return nil, nil, err
		}
		err = func() error {
			defer func() { _ = resp.Body.Close() }()
			z, err := decompress(u, &limited{r: resp.Body, n: maxDownload})
			if err != nil {
				return errors.New("a package list could not be expanded")
			}
			defer func() { _ = z.Close() }()
			return parseRPMPrimary(z, rows)
		}()
		if err != nil {
			return nil, nil, err
		}
		if len(rows) > MaxRows {
			return nil, nil, errors.New("the package lists are larger than the limit")
		}
	}
	if len(rows) == 0 {
		return nil, nil, errors.New("the package lists are empty")
	}
	out := make([]Row, 0, len(rows))
	for _, r := range rows {
		out = append(out, r)
	}
	return out, got, nil
}

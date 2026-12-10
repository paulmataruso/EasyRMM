package pkgindex

import (
	"compress/gzip"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/klauspost/compress/zstd"
	"github.com/ulikunitz/xz"

	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
)

// Hosts is the whole list of hosts the index is ever fetched from. A redirect
// to any other host is refused.
var Hosts = map[string]bool{
	"cdn.winget.microsoft.com": true,
	"community.chocolatey.org": true,
	"archive.ubuntu.com":       true,
	"deb.debian.org":           true,
	"dl.fedoraproject.org":     true,
	"repo.almalinux.org":       true,
	"dl.rockylinux.org":        true,
}

// Size limits of what upstream may send.
const (
	maxDownload   = 128 << 20 // compressed bytes of one file
	maxExpanded   = 512 << 20 // the same file expanded
	maxRepomd     = 1 << 20
	maxRedirects  = 5
	requestTimout = 3 * time.Minute
)

// errNotModified is a conditional request that found the data unchanged.
var errNotModified = errors.New("not modified")

// fetcher is the one way the index reaches upstream.
type fetcher struct {
	env     func() addrpolicy.Env
	resolve func(ctx context.Context, host string) ([]netip.Addr, error)
	version string
	// client replaces the policy client (tests); hostOK replaces the host list.
	client func() (*http.Client, error)
	hostOK func(host string) bool
	// wingetURL, chocoURL replace the sources' addresses (tests).
	wingetURL, chocoURL string
}

func (f *fetcher) policyClient() (*http.Client, error) {
	if f.client != nil {
		return f.client()
	}
	env := addrpolicy.Env{}
	if f.env != nil {
		env = f.env()
	}
	c, _, err := addrpolicy.NewClient(addrpolicy.Policy{Mode: addrpolicy.Organization, Env: env, Resolve: f.resolve}, nil)
	if err != nil {
		return nil, err
	}
	c.Timeout = requestTimout
	return c, nil
}

func (f *fetcher) allowed(u *url.URL) bool {
	if f.hostOK != nil {
		return f.hostOK(u.Hostname())
	}
	return u.Scheme == "https" && u.Port() == "" && Hosts[u.Hostname()]
}

// get does a GET of rawURL, following redirects only to allowed hosts. etag
// is sent as If-None-Match when not empty. The caller closes the body.
func (f *fetcher) get(ctx context.Context, rawURL, etag string) (*http.Response, error) {
	cl, err := f.policyClient()
	if err != nil {
		return nil, errors.New("the network policy refused the request")
	}
	for hop := 0; hop <= maxRedirects; hop++ {
		u, err := url.Parse(rawURL)
		if err != nil || !f.allowed(u) {
			return nil, errors.New("a host outside the fixed list was named")
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, rawURL, nil)
		if err != nil {
			return nil, err
		}
		req.Header.Set("User-Agent", "EasyRMM-pkgindex/"+f.version)
		if etag != "" {
			req.Header.Set("If-None-Match", etag)
		}
		resp, err := cl.Do(req)
		if err != nil {
			return nil, errors.New("the host could not be reached")
		}
		switch {
		case resp.StatusCode == http.StatusNotModified:
			_ = resp.Body.Close()
			return nil, errNotModified
		case resp.StatusCode >= 300 && resp.StatusCode < 400:
			loc := resp.Header.Get("Location")
			_ = resp.Body.Close()
			next, err := u.Parse(loc)
			if err != nil || loc == "" {
				return nil, errors.New("a bad redirect")
			}
			rawURL = next.String()
			continue
		case resp.StatusCode != http.StatusOK:
			_ = resp.Body.Close()
			return nil, fmt.Errorf("the host answered %d", resp.StatusCode)
		}
		return resp, nil
	}
	return nil, errors.New("too many redirects")
}

// limited reads at most n bytes and then fails, so a body cannot be endless.
type limited struct {
	r io.Reader
	n int64
}

var errTooBig = errors.New("the download is larger than the limit")

func (l *limited) Read(p []byte) (int, error) {
	if l.n <= 0 {
		return 0, errTooBig
	}
	if int64(len(p)) > l.n {
		p = p[:l.n]
	}
	n, err := l.r.Read(p)
	l.n -= int64(n)
	return n, err
}

// getFile downloads rawURL to a new temporary file (the caller removes it) and
// returns its path, with the ETag the host sent.
func (f *fetcher) getFile(ctx context.Context, rawURL, etag string) (path, newETag string, err error) {
	resp, err := f.get(ctx, rawURL, etag)
	if err != nil {
		return "", "", err
	}
	defer func() { _ = resp.Body.Close() }()
	tmp, err := os.CreateTemp("", "easyrmm-pkgindex-*")
	if err != nil {
		return "", "", errors.New("no space for the download")
	}
	if _, err := io.Copy(tmp, &limited{r: resp.Body, n: maxDownload}); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmp.Name())
		return "", "", err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmp.Name())
		return "", "", err
	}
	return tmp.Name(), resp.Header.Get("ETag"), nil
}

// decompress wraps r by the file name's extension: .gz, .xz, .zst, or none.
// The caller closes the result.
func decompress(name string, r io.Reader) (io.ReadCloser, error) {
	var out io.Reader
	closer := func() error { return nil }
	switch {
	case strings.HasSuffix(name, ".gz"):
		z, err := gzip.NewReader(r)
		if err != nil {
			return nil, err
		}
		out, closer = z, z.Close
	case strings.HasSuffix(name, ".xz"):
		z, err := xz.NewReader(r)
		if err != nil {
			return nil, err
		}
		out = z
	case strings.HasSuffix(name, ".zst"):
		z, err := zstd.NewReader(r, zstd.WithDecoderMaxMemory(maxExpanded))
		if err != nil {
			return nil, err
		}
		out, closer = z, func() error { z.Close(); return nil }
	default:
		out = r
	}
	return &readCloser{Reader: &limited{r: out, n: maxExpanded}, close: closer}, nil
}

type readCloser struct {
	io.Reader
	close func() error
}

func (c *readCloser) Close() error { return c.close() }

// clip makes untrusted text one short line of printable characters of at most
// limit bytes.
func clip(s string, limit int) string {
	s = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f || r == '�' {
			return ' '
		}
		return r
	}, s)
	s = strings.Join(strings.Fields(s), " ")
	if len(s) > limit {
		s = s[:limit]
		for len(s) > 0 && !validUTF8(s) {
			s = s[:len(s)-1]
		}
	}
	return s
}

func validUTF8(s string) bool { return strings.ToValidUTF8(s, "") == s }

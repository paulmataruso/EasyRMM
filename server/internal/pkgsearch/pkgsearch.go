// Package pkgsearch looks up package IDs in the public Chocolatey community
// catalog for the console's package picker (ADR-0106, D11). The server sends
// only the search term, to one fixed host, through the address policy; an
// instance setting turns lookups off.
//
// The answer is the same shape the device search gives (see Response), so the
// picker handles both alike.
package pkgsearch

import (
	"context"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"golang.org/x/time/rate"

	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// Fixed facts of the one destination and of the limits.
const (
	Host       = "community.chocolatey.org"
	MaxResults = 25
	MaxBody    = 256 << 10
	// Timeout is the whole request.
	Timeout = 8 * time.Second

	cacheTTL     = 5 * time.Minute
	cacheMax     = 500
	perUserLimit = 30 // searches a minute
	instanceCap  = 60 // outbound lookups a minute
	userKeep     = 4096

	MinTerm = 2
	MaxTerm = 64
)

// Source names the package source a search is for.
const (
	SourceChoco  = "choco"
	SourceWinget = "winget"
	SourceApt    = "apt"
	SourceDnf    = "dnf"
)

// Via says where an answer came from.
const (
	ViaIndex  = "index"
	ViaDevice = "device"
)

// Result is one package.
type Result struct {
	ID        string `json:"id"`
	Name      string `json:"name"`
	Version   string `json:"version"`
	Publisher string `json:"publisher"`
	Summary   string `json:"summary"`
	Source    string `json:"source"`
}

// Response is the search API's answer, for every source and route.
//
// Disabled is true when the instance switch is off: Results is empty and the
// picker offers only a search on a device. Note is a sentence for people
// (stale answer, truncated, lookups off, a device's last apt update).
type Response struct {
	Results   []Result `json:"results"`
	Via       string   `json:"via"`
	Truncated bool     `json:"truncated"`
	Disabled  bool     `json:"disabled"`
	Note      string   `json:"note"`
	// DeviceID and DeviceName say which computer answered a search on a device.
	DeviceID   string `json:"deviceId,omitempty"`
	DeviceName string `json:"deviceName,omitempty"`
	// IndexedAt (RFC 3339) is when the server's package index that answered was
	// last loaded, and Release is the OS release it was for ("all" for winget
	// and Chocolatey). Both are empty for an answer that is not from the index.
	IndexedAt string `json:"indexedAt,omitempty"`
	Release   string `json:"release,omitempty"`
}

var (
	termPattern = regexp.MustCompile(`^[A-Za-z0-9 ._+:-]+$`)
	// idPattern is the package ID rule of Chocolatey (jobs.managers).
	idPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$`)
)

// ValidTerm checks a search term: 2 to 64 characters from a fixed set, and
// not starting with a dash. The device search uses the same rule.
func ValidTerm(q string) (string, error) {
	q = strings.TrimSpace(q)
	switch {
	case len(q) < MinTerm || len(q) > MaxTerm:
		return "", apperr.Invalid("q", fmt.Sprintf("Type %d to %d characters.", MinTerm, MaxTerm))
	case !termPattern.MatchString(q) || strings.HasPrefix(q, "-"):
		return "", apperr.Invalid("q", "Use letters, digits, spaces and . _ + : - only, and do not start with a dash.")
	}
	return q, nil
}

// Settings says whether lookups are on. An error is a failure, not "off".
type Settings interface {
	Enabled(ctx context.Context) (bool, error)
}

// SettingsFunc makes a Settings of a function.
type SettingsFunc func(ctx context.Context) (bool, error)

// Enabled calls f.
func (f SettingsFunc) Enabled(ctx context.Context) (bool, error) { return f(ctx) }

// Service is the Chocolatey lookup.
type Service struct {
	settings Settings
	env      func() addrpolicy.Env
	version  string
	// resolve is the name lookup; nil is the system resolver (tests set it).
	resolve func(ctx context.Context, host string) ([]netip.Addr, error)
	now     func() time.Time
	// client makes the HTTP client for one fetch; tests replace it.
	client func() (*http.Client, error)
	// base is the URL the query is added to.
	base string

	outbound *rate.Limiter

	mu     sync.Mutex
	users  map[string]*rate.Limiter
	cache  map[string]cached
	flight map[string]*call
}

type cached struct {
	at        time.Time
	results   []Result
	truncated bool
}

type call struct {
	done      chan struct{}
	results   []Result
	truncated bool
	err       error
}

// New builds the service. env gives the address policy's view of the server's
// networks (nil: none known); version goes in the User-Agent.
func New(s Settings, env func() addrpolicy.Env, version string) *Service {
	if env == nil {
		env = func() addrpolicy.Env { return addrpolicy.Env{} }
	}
	svc := &Service{
		settings: s, env: env, version: version, now: time.Now,
		base:     "https://" + Host + "/api/v2/Search()",
		outbound: rate.NewLimiter(rate.Every(time.Minute/instanceCap), instanceCap),
		users:    map[string]*rate.Limiter{}, cache: map[string]cached{}, flight: map[string]*call{},
	}
	svc.client = svc.policyClient
	return svc
}

// policyClient is the client of one fetch: the organization policy with no
// approvals, so private, local and the server's own addresses are refused,
// whatever the name resolves to.
func (s *Service) policyClient() (*http.Client, error) {
	p := addrpolicy.Policy{Mode: addrpolicy.Organization, Env: s.env(), Resolve: s.resolve}
	c, _, err := addrpolicy.NewClient(p, nil)
	if err != nil {
		return nil, err
	}
	c.Timeout = Timeout
	return c, nil
}

// Search answers a Chocolatey community search. user keys the per-user rate
// limit; the term is never logged.
func (s *Service) Search(ctx context.Context, user, q string) (*Response, error) {
	q, err := ValidTerm(q)
	if err != nil {
		return nil, err
	}
	if !s.allow(user) {
		return nil, apperr.TooMany("search_rate", "Too many searches. Wait a moment.", 5*time.Second)
	}
	on, err := s.settings.Enabled(ctx)
	if err != nil {
		return nil, err
	}
	if !on {
		return &Response{Results: []Result{}, Via: ViaIndex, Disabled: true,
			Note: "Package lookups from this server are turned off in Settings, General. Search on a computer instead."}, nil
	}
	res, trunc, stale, err := s.lookup(ctx, strings.ToLower(q))
	if err != nil {
		return nil, err
	}
	out := &Response{Results: res, Via: ViaIndex, Truncated: trunc}
	switch {
	case stale:
		out.Note = "The Chocolatey community catalog did not answer; these are the last results."
	case trunc:
		out.Note = fmt.Sprintf("Showing the first %d matches. Type more to narrow them.", MaxResults)
	}
	return out, nil
}

func (s *Service) allow(user string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	l := s.users[user]
	if l == nil {
		if len(s.users) >= userKeep {
			s.users = map[string]*rate.Limiter{}
		}
		l = rate.NewLimiter(rate.Every(time.Minute/perUserLimit), perUserLimit)
		s.users[user] = l
	}
	return l.Allow()
}

// lookup serves from the cache, else fetches once for every caller waiting on
// the same term, and falls back to a stale answer when the fetch fails.
func (s *Service) lookup(ctx context.Context, key string) (res []Result, trunc, stale bool, err error) {
	s.mu.Lock()
	c, hit := s.cache[key]
	if hit && s.now().Sub(c.at) < cacheTTL {
		s.mu.Unlock()
		return c.results, c.truncated, false, nil
	}
	f := s.flight[key]
	lead := f == nil
	if lead {
		f = &call{done: make(chan struct{})}
		s.flight[key] = f
	}
	s.mu.Unlock()

	if lead {
		// The fetch outlives one caller's cancellation but not its timeout.
		f.results, f.truncated, f.err = s.fetch(context.WithoutCancel(ctx), key)
		s.mu.Lock()
		delete(s.flight, key)
		if f.err == nil {
			s.store(key, cached{at: s.now(), results: f.results, truncated: f.truncated})
		}
		s.mu.Unlock()
		close(f.done)
	} else {
		select {
		case <-f.done:
		case <-ctx.Done():
			return nil, false, false, ctx.Err()
		}
	}
	if f.err == nil {
		return f.results, f.truncated, false, nil
	}
	if hit {
		return c.results, c.truncated, true, nil
	}
	return nil, false, false, f.err
}

// store keeps an answer, dropping the oldest when full. s.mu is held.
func (s *Service) store(key string, c cached) {
	if len(s.cache) >= cacheMax {
		var oldest string
		var at time.Time
		for k, v := range s.cache {
			if oldest == "" || v.at.Before(at) {
				oldest, at = k, v.at
			}
		}
		delete(s.cache, oldest)
	}
	s.cache[key] = c
}

// unavailable is what a failed lookup is, to the caller: never the network's
// own text, which may name an address.
func unavailable() error {
	return apperr.Unavailable("search_unavailable", "The Chocolatey community catalog could not be reached from this server. Type the package ID, or search on a computer.")
}

// query builds the OData query. The term is the only variable: a quote is
// doubled (OData's escape) and the whole value is query-escaped.
func (s *Service) query(q string) string {
	v := url.Values{}
	v.Set("$filter", "IsLatestVersion")
	v.Set("searchTerm", "'"+strings.ReplaceAll(q, "'", "''")+"'")
	v.Set("targetFramework", "''")
	v.Set("includePrerelease", "false")
	v.Set("$top", fmt.Sprint(MaxResults))
	return s.base + "?" + v.Encode()
}

func (s *Service) fetch(ctx context.Context, q string) ([]Result, bool, error) {
	if !s.outbound.Allow() {
		return nil, false, apperr.TooMany("search_busy", "Searches are busy. Wait a moment.", 10*time.Second)
	}
	ctx, cancel := context.WithTimeout(ctx, Timeout)
	defer cancel()
	cl, err := s.client()
	if err != nil {
		return nil, false, unavailable()
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, s.query(q), nil)
	if err != nil {
		return nil, false, unavailable()
	}
	req.Header.Set("User-Agent", "EasyRMM-pkgsearch/"+s.version)
	req.Header.Set("Accept", "application/atom+xml")
	resp, err := cl.Do(req)
	if err != nil {
		return nil, false, unavailable()
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		return nil, false, unavailable()
	}
	res, trunc, err := Parse(resp.Body)
	if err != nil {
		return nil, false, unavailable()
	}
	return res, trunc, nil
}

type atomEntry struct {
	Title   string `xml:"title"`
	Summary string `xml:"summary"`
	Author  struct {
		Name string `xml:"name"`
	} `xml:"author"`
	Props struct {
		Version string `xml:"Version"`
		Title   string `xml:"Title"`
	} `xml:"properties"`
}

// Parse reads an OData Atom page entry by entry, at most MaxBody bytes of it,
// so a body cut at the limit still gives the entries that arrived whole.
// Every field is untrusted text: capped, and a row whose ID is not a package
// ID is dropped.
func Parse(r io.Reader) (results []Result, truncated bool, err error) {
	lr := &io.LimitedReader{R: r, N: MaxBody}
	dec := xml.NewDecoder(lr)
	results = []Result{}
	for {
		tok, terr := dec.Token()
		if terr != nil {
			switch {
			case lr.N <= 0:
				return results, true, nil // cut at the size limit
			case errors.Is(terr, io.EOF):
				return results, truncated, nil
			}
			return nil, false, terr
		}
		se, ok := tok.(xml.StartElement)
		if !ok || se.Name.Local != "entry" {
			continue
		}
		var e atomEntry
		if derr := dec.DecodeElement(&e, &se); derr != nil {
			if lr.N <= 0 {
				return results, true, nil
			}
			return nil, false, derr
		}
		id := strings.TrimSpace(e.Title)
		if !idPattern.MatchString(id) {
			continue
		}
		if len(results) == MaxResults {
			return results, true, nil
		}
		name := clip(e.Props.Title, 128)
		if name == "" {
			name = id
		}
		results = append(results, Result{
			ID: id, Name: name, Version: clip(e.Props.Version, 64), Publisher: clip(e.Author.Name, 128),
			Summary: clip(e.Summary, 200), Source: SourceChoco,
		})
	}
}

// clip makes untrusted text one short line of printable characters.
func clip(s string, limit int) string {
	s = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f || r == utf8.RuneError {
			return ' '
		}
		return r
	}, s)
	s = strings.Join(strings.Fields(s), " ")
	if len(s) > limit {
		s = s[:limit]
		for !utf8.ValidString(s) {
			s = s[:len(s)-1]
		}
	}
	return s
}

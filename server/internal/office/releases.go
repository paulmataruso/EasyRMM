package office

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
)

// FeedURL is the release feed behind Microsoft's Office Customization Tool
// (ADR-0105 D5). It is not documented as a contract, so every field is
// checked and the options keep working without it: the embedded fallback
// lists channels and products but no builds. The URL is fixed in code; no
// request, setting or tenant value reaches it.
const FeedURL = "https://clients.config.office.net/releases/v1.0/OfficeReleases"

// Feed limits and timing.
const (
	// MaxFeedBytes caps the body read (the feed is about 17 KB).
	MaxFeedBytes = 1 << 20
	// CacheTTL is how long a read is used before the next one (D5: 6 hours).
	CacheTTL = 6 * time.Hour
	// RetryAfterFailure is the wait before the next try after a failed read.
	RetryAfterFailure = 15 * time.Minute
	// MaxBuildsPerChannel is how many recent builds a channel offers.
	MaxBuildsPerChannel = 20
	// lastGoodFile is the on-disk copy of the last good feed body.
	lastGoodFile = "office-releases.json"
)

// feedRelease and feedChannel are the parts of the feed that are read.
type feedRelease struct {
	LegacyVersion    string `json:"legacyVersion"`
	ReleaseVersion   string `json:"releaseVersion"`
	AvailabilityDate string `json:"availabilityDate"`
}

type feedChannel struct {
	ChannelID      string        `json:"channelId"`
	LatestVersion  string        `json:"latestVersion"`
	OfficeVersions []feedRelease `json:"officeVersions"`
}

var errFeedShape = errors.New("the release feed is not in the expected form")

// ParseFeed reads the feed's JSON into per-channel builds, for the channels
// EasyRMM offers (others, such as the beta channel, are dropped). Builds that
// are not a 16.0.n.n version are dropped, builds are listed newest first and
// at most MaxBuildsPerChannel are kept. A body that is not an array of
// channels, or holds none of ours, is an error.
func ParseFeed(r io.Reader) (map[string]FeedChannel, error) {
	body, err := io.ReadAll(io.LimitReader(r, MaxFeedBytes+1))
	if err != nil {
		return nil, err
	}
	if len(body) > MaxFeedBytes {
		return nil, fmt.Errorf("the release feed is larger than %d bytes", MaxFeedBytes)
	}
	var raw []feedChannel
	if err := json.Unmarshal(body, &raw); err != nil {
		return nil, errFeedShape
	}
	out := map[string]FeedChannel{}
	for _, c := range raw {
		if _, ok := ChannelByID(c.ChannelID); !ok {
			continue
		}
		var builds []Build
		seen := map[string]bool{}
		for _, v := range c.OfficeVersions {
			if !versionRe.MatchString(v.LegacyVersion) || seen[v.LegacyVersion] {
				continue
			}
			seen[v.LegacyVersion] = true
			b := Build{Version: v.LegacyVersion}
			if len(v.ReleaseVersion) <= 8 {
				b.ReleaseVersion = v.ReleaseVersion
			}
			if t, err := time.Parse(time.RFC3339, v.AvailabilityDate); err == nil && t.Year() > 2000 {
				b.AvailableOn = t.UTC().Format("2006-01-02")
			}
			builds = append(builds, b)
		}
		// Newest first: by date, then by version text for builds of one day.
		slices.SortStableFunc(builds, func(a, b Build) int {
			if a.AvailableOn != b.AvailableOn {
				if a.AvailableOn > b.AvailableOn {
					return -1
				}
				return 1
			}
			if a.Version > b.Version {
				return -1
			} else if a.Version < b.Version {
				return 1
			}
			return 0
		})
		if len(builds) > MaxBuildsPerChannel {
			builds = builds[:MaxBuildsPerChannel]
		}
		if len(builds) == 0 {
			continue
		}
		latest := c.LatestVersion
		if !versionRe.MatchString(latest) {
			latest = builds[0].Version
		}
		out[c.ChannelID] = FeedChannel{LatestVersion: latest, Builds: builds}
	}
	if len(out) == 0 {
		return nil, errFeedShape
	}
	return out, nil
}

// FeedConfig is what NewFeed needs.
type FeedConfig struct {
	// Env is the address policy's view of the server; the feed is dialed
	// under the strict policy for destinations outside the deployment
	// (public addresses only). Nil uses an empty Env.
	Env func() addrpolicy.Env
	// Enabled is the instance setting that turns outbound lookups off; nil
	// means on. When it answers false the feed makes no request and the
	// options offer the newest build only.
	Enabled func() bool
	// Dir holds the last good body; empty keeps no copy on disk.
	Dir string
	// Client replaces the policy-bound client (tests).
	Client *http.Client
	// URL replaces FeedURL (tests).
	URL string
	// Now replaces the clock (tests).
	Now func() time.Time
	Log *slog.Logger
}

// Feed is the cached release feed: it is read at most every CacheTTL, and
// the options are served from memory.
type Feed struct {
	cfg FeedConfig

	mu      sync.Mutex
	snap    map[string]FeedChannel
	asOf    time.Time
	lastErr error
	nextTry time.Time
}

// NewFeed makes the feed cache; Run starts it.
func NewFeed(cfg FeedConfig) *Feed {
	if cfg.Now == nil {
		cfg.Now = time.Now
	}
	if cfg.URL == "" {
		cfg.URL = FeedURL
	}
	if cfg.Log == nil {
		cfg.Log = slog.Default()
	}
	return &Feed{cfg: cfg}
}

func (f *Feed) enabled() bool { return f.cfg.Enabled == nil || f.cfg.Enabled() }

// client is the HTTP client for one read: bound to the address policy as of
// now, since the policy's view of the server changes.
func (f *Feed) client() (*http.Client, error) {
	if f.cfg.Client != nil {
		return f.cfg.Client, nil
	}
	var env addrpolicy.Env
	if f.cfg.Env != nil {
		env = f.cfg.Env()
	}
	c, _, err := addrpolicy.NewClient(addrpolicy.Policy{Mode: addrpolicy.Organization, Env: env}, nil)
	return c, err
}

// Refresh reads the feed once and replaces the cache with it. A failure
// keeps the last good copy (the options then say it is stale). It makes no
// request when lookups are off.
func (f *Feed) Refresh(ctx context.Context) error {
	if !f.enabled() {
		return nil
	}
	snap, body, err := f.fetch(ctx)
	f.mu.Lock()
	defer f.mu.Unlock()
	now := f.cfg.Now()
	if err != nil {
		f.lastErr = err
		f.nextTry = now.Add(RetryAfterFailure)
		return err
	}
	f.snap, f.asOf, f.lastErr, f.nextTry = snap, now, nil, now.Add(CacheTTL)
	f.saveLastGood(body)
	return nil
}

func (f *Feed) fetch(ctx context.Context) (map[string]FeedChannel, []byte, error) {
	c, err := f.client()
	if err != nil {
		return nil, nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, addrpolicy.RequestTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, f.cfg.URL, nil)
	if err != nil {
		return nil, nil, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "EasyRMM")
	resp, err := c.Do(req)
	if err != nil {
		// Never the URL's text: the cause only.
		var ue interface{ Unwrap() error }
		if errors.As(err, &ue) && ue.Unwrap() != nil {
			err = ue.Unwrap()
		}
		return nil, nil, fmt.Errorf("the Office release feed could not be read: %w", err)
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		return nil, nil, fmt.Errorf("the Office release feed answered %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, MaxFeedBytes+1))
	if err != nil {
		return nil, nil, fmt.Errorf("the Office release feed could not be read: %w", err)
	}
	snap, err := ParseFeed(bytes.NewReader(body))
	if err != nil {
		return nil, nil, err
	}
	return snap, body, nil
}

func (f *Feed) saveLastGood(body []byte) {
	if f.cfg.Dir == "" {
		return
	}
	path := filepath.Join(f.cfg.Dir, lastGoodFile)
	tmp, err := os.CreateTemp(f.cfg.Dir, ".office-releases-*")
	if err != nil {
		f.cfg.Log.Warn("office release feed: cannot keep a copy", "err", err)
		return
	}
	_, werr := tmp.Write(body)
	cerr := tmp.Close()
	if werr != nil || cerr != nil || os.Rename(tmp.Name(), path) != nil {
		_ = os.Remove(tmp.Name())
		f.cfg.Log.Warn("office release feed: cannot keep a copy")
	}
}

// LoadLastGood reads the on-disk copy, if any, so that the options have
// builds before the first read succeeds. It is marked stale until a read does.
func (f *Feed) LoadLastGood() {
	if f.cfg.Dir == "" {
		return
	}
	path := filepath.Join(f.cfg.Dir, lastGoodFile)
	fi, err := os.Stat(path)
	if err != nil || !fi.Mode().IsRegular() || fi.Size() > MaxFeedBytes {
		return
	}
	fh, err := os.Open(path) //nolint:gosec // the server's own file under its data directory
	if err != nil {
		return
	}
	defer func() { _ = fh.Close() }()
	snap, err := ParseFeed(fh)
	if err != nil {
		return
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.snap == nil {
		f.snap, f.asOf = snap, fi.ModTime()
	}
}

// Run loads the last good copy, reads the feed, and reads it again every
// CacheTTL (every RetryAfterFailure after a failure) until ctx ends.
func (f *Feed) Run(ctx context.Context) {
	f.LoadLastGood()
	for {
		if f.enabled() {
			if err := f.Refresh(ctx); err != nil {
				f.cfg.Log.Warn("office release feed", "err", err)
			}
		}
		wait := time.Minute // re-check the setting every minute while off
		f.mu.Lock()
		if f.enabled() && !f.nextTry.IsZero() {
			wait = max(f.nextTry.Sub(f.cfg.Now()), time.Second)
		}
		f.mu.Unlock()
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
	}
}

// Snapshot is the data the options are built from; nil when lookups are off
// or nothing has been read.
func (f *Feed) Snapshot() *FeedSnapshot {
	if !f.enabled() {
		return nil
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.snap == nil {
		return nil
	}
	return &FeedSnapshot{
		AsOf:     f.asOf,
		Stale:    f.lastErr != nil || f.cfg.Now().Sub(f.asOf) > 2*CacheTTL,
		Channels: f.snap,
	}
}

// Options is GET /software/office/options from the cache; it makes no
// request.
func (f *Feed) Options() Options { return BuildOptions(f.Snapshot()) }

// Known reports whether version is a build of channel in the feed. Without a
// feed (lookups off, nothing read yet) no build is known, so a pin is refused
// and the install takes the newest.
func (f *Feed) Known(channel, version string) bool {
	s := f.Snapshot()
	if s == nil {
		return false
	}
	for _, b := range s.Channels[channel].Builds {
		if b.Version == version {
			return true
		}
	}
	return false
}

// Latest returns the channel's newest build, or "" when the feed is off or has
// not been read.
func (f *Feed) Latest(channel string) string {
	s := f.Snapshot()
	if s == nil {
		return ""
	}
	return s.Channels[channel].LatestVersion
}

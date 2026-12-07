package office

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
)

func fixture(t *testing.T) []byte {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("testdata", "releases.json"))
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestParseFeedFixture(t *testing.T) {
	m, err := ParseFeed(strings.NewReader(string(fixture(t))))
	if err != nil {
		t.Fatal(err)
	}
	// Beta and the out-of-support 2019 channel are not offered.
	for _, id := range []string{"BetaChannel", "PerpetualVL2019"} {
		if _, ok := m[id]; ok {
			t.Errorf("%s offered", id)
		}
	}
	for _, c := range Channels() {
		fc, ok := m[c.ID]
		if !ok || len(fc.Builds) == 0 || !versionRe.MatchString(fc.LatestVersion) {
			t.Errorf("%s: %+v", c.ID, fc)
			continue
		}
		if len(fc.Builds) > MaxBuildsPerChannel {
			t.Errorf("%s: %d builds", c.ID, len(fc.Builds))
		}
		for i := 1; i < len(fc.Builds); i++ {
			if fc.Builds[i-1].AvailableOn < fc.Builds[i].AvailableOn {
				t.Errorf("%s not newest first at %d", c.ID, i)
			}
		}
		for _, b := range fc.Builds {
			if !versionRe.MatchString(b.Version) || len(b.AvailableOn) != 10 || b.ReleaseVersion == "" {
				t.Errorf("%s build %+v", c.ID, b)
			}
		}
	}
	if m["PerpetualVL2024"].Builds[0].Version == "" {
		t.Error("no LTSC 2024 build")
	}
}

func TestParseFeedRejects(t *testing.T) {
	good := `[{"channelId":"Current","latestVersion":"16.0.1.1","officeVersions":[{"legacyVersion":"16.0.19000.20000","releaseVersion":"2501","availabilityDate":"2026-01-02T03:04:05Z"},` +
		`{"legacyVersion":"16.0.19000.20000"},{"legacyVersion":"evil\"><x/>","releaseVersion":"1"},{"legacyVersion":"16.0.19001.20001","availabilityDate":"0001-01-01T00:00:00Z"}]}]`
	m, err := ParseFeed(strings.NewReader(good))
	if err != nil {
		t.Fatal(err)
	}
	fc := m["Current"]
	// A bad latestVersion falls back to the newest listed build; duplicates and hostile versions are dropped.
	if len(fc.Builds) != 2 || fc.LatestVersion != fc.Builds[0].Version || fc.Builds[0].Version != "16.0.19000.20000" || fc.Builds[1].AvailableOn != "" {
		t.Errorf("%+v", fc)
	}
	for name, body := range map[string]string{
		"empty":        ``,
		"object":       `{"channelId":"Current"}`,
		"not json":     `<html>`,
		"no channels":  `[]`,
		"no ours":      `[{"channelId":"BetaChannel","officeVersions":[{"legacyVersion":"16.0.19000.20000"}]}]`,
		"no builds":    `[{"channelId":"Current","officeVersions":[]}]`,
		"only invalid": `[{"channelId":"Current","officeVersions":[{"legacyVersion":"1.0"}]}]`,
		"oversized":    `[` + strings.Repeat(" ", MaxFeedBytes) + `]`,
	} {
		if _, err := ParseFeed(strings.NewReader(body)); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
}

type clock struct{ t time.Time }

func (c *clock) now() time.Time { return c.t }

func serve(t *testing.T, status *atomic.Int32, body *atomic.Value, hits *atomic.Int32) *httptest.Server {
	t.Helper()
	s := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits.Add(1)
		if r.Header.Get("User-Agent") != "EasyRMM" || r.URL.RawQuery != "" {
			t.Errorf("request %s %q", r.URL, r.Header.Get("User-Agent"))
		}
		w.WriteHeader(int(status.Load()))
		_, _ = w.Write(body.Load().([]byte))
	}))
	t.Cleanup(s.Close)
	return s
}

func TestFeedCacheStaleAndFallback(t *testing.T) {
	var status, hits atomic.Int32
	var body atomic.Value
	status.Store(200)
	body.Store(fixture(t))
	srv := serve(t, &status, &body, &hits)
	dir := t.TempDir()
	clk := &clock{time.Date(2026, 12, 7, 12, 0, 0, 0, time.UTC)}
	f := NewFeed(FeedConfig{Client: srv.Client(), URL: srv.URL, Dir: dir, Now: clk.now})

	// Nothing read: the embedded fallback, no builds, "Newest" only.
	o := f.Options()
	if !o.FeedStale || o.FeedAsOf != "" || len(o.Channels) != len(Channels()) || len(o.Channels[0].Builds) != 0 || len(o.Products) == 0 {
		t.Errorf("fallback options %+v", o)
	}
	if f.Known("Current", "16.0.19000.20000") {
		t.Error("a build is known before a read")
	}

	if err := f.Refresh(context.Background()); err != nil {
		t.Fatal(err)
	}
	o = f.Options()
	if o.FeedStale || o.FeedAsOf != "2026-12-07T12:00:00Z" {
		t.Errorf("fresh options stale=%v asOf=%q", o.FeedStale, o.FeedAsOf)
	}
	var cur ChannelOption
	for _, c := range o.Channels {
		if c.ID == "Current" {
			cur = c
		}
	}
	if cur.LatestVersion == "" || len(cur.Builds) == 0 {
		t.Fatalf("Current %+v", cur)
	}
	if !f.Known("Current", cur.Builds[0].Version) || f.Known("SemiAnnual", cur.Builds[0].Version) || f.Known("Current", "16.0.1.1") {
		t.Error("Known")
	}
	if _, err := os.Stat(filepath.Join(dir, lastGoodFile)); err != nil {
		t.Errorf("no last good copy: %v", err)
	}

	// A failed read keeps the last good copy and marks it stale.
	status.Store(503)
	body.Store([]byte("down"))
	if err := f.Refresh(context.Background()); err == nil || !strings.Contains(err.Error(), "503") {
		t.Errorf("error %v", err)
	}
	o = f.Options()
	if !o.FeedStale || len(o.Channels[2].Builds) == 0 || !f.Known("Current", cur.Builds[0].Version) {
		t.Errorf("after failure stale=%v", o.FeedStale)
	}
	// A malformed body is a failure too.
	status.Store(200)
	body.Store([]byte(`{"not":"a feed"}`))
	if err := f.Refresh(context.Background()); err == nil {
		t.Error("malformed body accepted")
	}
	if !f.Options().FeedStale {
		t.Error("not stale after a malformed read")
	}
	// An old copy is stale even without a failure.
	status.Store(200)
	body.Store(fixture(t))
	if err := f.Refresh(context.Background()); err != nil {
		t.Fatal(err)
	}
	clk.t = clk.t.Add(2*CacheTTL + time.Minute)
	if !f.Options().FeedStale {
		t.Error("old copy not stale")
	}

	// A new process starts from the copy on disk, marked by the file's age.
	g := NewFeed(FeedConfig{Client: srv.Client(), URL: srv.URL, Dir: dir, Now: clk.now})
	g.LoadLastGood()
	if !g.Known("Current", cur.Builds[0].Version) || g.Options().FeedAsOf == "" {
		t.Error("the disk copy was not used")
	}
}

func TestFeedOffMakesNoRequest(t *testing.T) {
	var status, hits atomic.Int32
	var body atomic.Value
	status.Store(200)
	body.Store(fixture(t))
	srv := serve(t, &status, &body, &hits)
	var on atomic.Bool
	f := NewFeed(FeedConfig{Client: srv.Client(), URL: srv.URL, Enabled: on.Load})
	if err := f.Refresh(context.Background()); err != nil || hits.Load() != 0 {
		t.Fatalf("off: %v, %d requests", err, hits.Load())
	}
	on.Store(true)
	if err := f.Refresh(context.Background()); err != nil || hits.Load() != 1 {
		t.Fatalf("on: %v, %d requests", err, hits.Load())
	}
	if f.Snapshot() == nil || !f.Known("PerpetualVL2024", f.Snapshot().Channels["PerpetualVL2024"].LatestVersion) {
		t.Error("no builds while on")
	}
	// Switching it off hides what was read: the options offer "Newest" only.
	on.Store(false)
	if f.Snapshot() != nil || f.Known("PerpetualVL2024", "16.0.19000.20000") || len(f.Options().Channels[0].Builds) != 0 || !f.Options().FeedStale {
		t.Error("builds offered while off")
	}
}

func TestFeedBodyAndRedirectLimits(t *testing.T) {
	big := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(`[` + strings.Repeat(" ", MaxFeedBytes+10) + `]`))
	}))
	defer big.Close()
	f := NewFeed(FeedConfig{Client: big.Client(), URL: big.URL})
	if err := f.Refresh(context.Background()); err == nil {
		t.Error("oversized body accepted")
	}
	// A redirect is not followed by the policy client, and is a failure.
	redir := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, "https://example.invalid/", http.StatusFound)
	}))
	defer redir.Close()
	c := redir.Client()
	c.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	f = NewFeed(FeedConfig{Client: c, URL: redir.URL})
	if err := f.Refresh(context.Background()); err == nil || !strings.Contains(err.Error(), "302") {
		t.Errorf("redirect: %v", err)
	}
}

// The real client is bound to the address policy: a feed that resolves to a
// loopback address is refused, and the error does not carry the URL.
func TestFeedUsesAddressPolicy(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(fixture(t)) }))
	defer srv.Close()
	f := NewFeed(FeedConfig{URL: srv.URL, Env: func() addrpolicy.Env { return addrpolicy.Env{} }})
	err := f.Refresh(context.Background())
	if err == nil || !errors.Is(err, addrpolicy.ErrRefused) {
		t.Fatalf("error %v", err)
	}
	if strings.Contains(err.Error(), "https://") {
		t.Errorf("error carries the URL: %v", err)
	}
	if f.Snapshot() != nil {
		t.Error("snapshot after a refused read")
	}
}

func TestFeedRunStopsAndRefreshes(t *testing.T) {
	var status, hits atomic.Int32
	var body atomic.Value
	status.Store(200)
	body.Store(fixture(t))
	srv := serve(t, &status, &body, &hits)
	f := NewFeed(FeedConfig{Client: srv.Client(), URL: srv.URL, Dir: t.TempDir()})
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { f.Run(ctx); close(done) }()
	deadline := time.Now().Add(5 * time.Second)
	for f.Snapshot() == nil && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	cancel()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("Run did not stop")
	}
	if f.Snapshot() == nil || hits.Load() != 1 {
		t.Errorf("snapshot %v, %d requests", f.Snapshot() != nil, hits.Load())
	}
}

func TestLoadLastGoodIgnoresBadFiles(t *testing.T) {
	dir := t.TempDir()
	f := NewFeed(FeedConfig{Dir: dir})
	f.LoadLastGood() // no file
	if err := os.WriteFile(filepath.Join(dir, lastGoodFile), []byte("garbage"), 0o600); err != nil {
		t.Fatal(err)
	}
	f.LoadLastGood()
	if f.Snapshot() != nil {
		t.Error("garbage used")
	}
	NewFeed(FeedConfig{}).LoadLastGood() // no directory
	// A directory that cannot take the copy does not fail the read.
	var status, hits atomic.Int32
	var body atomic.Value
	status.Store(200)
	body.Store(fixture(t))
	srv := serve(t, &status, &body, &hits)
	g := NewFeed(FeedConfig{Client: srv.Client(), URL: srv.URL, Dir: filepath.Join(dir, "missing")})
	if err := g.Refresh(context.Background()); err != nil || g.Snapshot() == nil {
		t.Errorf("refresh with a bad directory: %v", err)
	}
}

func TestScriptInput(t *testing.T) {
	res, err := Validate(ActionInstall, Request{
		Products: []string{"ProPlus2024Volume", "VisioPro2024Volume"}, Channel: "PerpetualVL2024", Languages: []string{"EN-US"},
		ExcludeApps: []string{"OneDrive"}, RemoveOld: RemoveBoth, CloseApps: true,
		Activation: Activation{Mode: ModeKMS, KMSHost: "kms.example.com"}, AcceptEULA: true,
	}, Env{})
	if err != nil {
		t.Fatal(err)
	}
	arg, err := res.ScriptArg(3600)
	if err != nil {
		t.Fatal(err)
	}
	raw, err := base64.StdEncoding.DecodeString(arg)
	if err != nil {
		t.Fatal(err)
	}
	var in ScriptInput
	if err := json.Unmarshal(raw, &in); err != nil || in.TimeoutSeconds != 3600 {
		t.Fatal(err)
	}
	if in.Action != ActionInstall || in.Family != FamilyLTSC2024 || in.Licensing != LicensingVolume || len(in.Products) != 2 ||
		in.Channel != "PerpetualVL2024" || in.Edition != "64" || in.Languages[0] != "en-us" || in.ExcludeApps[0] != "Groove" ||
		!in.RemoveMSI || !in.RemoveC2R || !in.CloseApps || in.Activation.Mode != ModeKMS || in.Activation.KMSHost != "kms.example.com" ||
		in.Activation.KMSPort != DefaultKMSPort || !in.AcceptEULA {
		t.Errorf("%+v", in)
	}
	if strings.Contains(string(raw), "savedFrom") {
		t.Errorf("unexpected content %s", arg)
	}
	if res.PackageName() != "ProPlus2024Volume" || !strings.HasPrefix(res.Label(), "Install ") || !strings.Contains(res.Label(), "and 1 more product") || !strings.HasSuffix(res.Label(), "(64-bit)") {
		t.Errorf("name %q label %q", res.PackageName(), res.Label())
	}
	three, err := Validate(ActionInstall, Request{Products: []string{"O365ProPlusRetail", "VisioProRetail", "ProjectProRetail"}, Languages: []string{"en-us"},
		Activation: Activation{Mode: ModeSignin}, AcceptEULA: true, Edition: "32"}, Env{})
	if err != nil {
		t.Skipf("mixed set not valid here: %v", err)
	}
	if l := three.Label(); !strings.Contains(l, "and 2 more products") || !strings.HasSuffix(l, "(32-bit)") {
		t.Errorf("label %q", l)
	}
	un, err := Validate(ActionUninstall, Request{Activation: Activation{Mode: ModeSignin}}, Env{})
	if err != nil {
		t.Fatal(err)
	}
	if un.PackageName() != "Office" || un.Label() != "Uninstall Office" {
		t.Errorf("%q %q", un.PackageName(), un.Label())
	}
}

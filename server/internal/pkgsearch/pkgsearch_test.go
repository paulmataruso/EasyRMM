package pkgsearch

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

type setting struct {
	on  bool
	err error
}

func (s setting) Enabled(context.Context) (bool, error) { return s.on, s.err }

func fixture(t *testing.T) []byte {
	t.Helper()
	b, err := os.ReadFile("testdata/search_7zip.xml")
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// serving makes a service whose client talks to an httptest server.
func serving(t *testing.T, h http.HandlerFunc) (*Service, *atomic.Int32) {
	t.Helper()
	var n atomic.Int32
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n.Add(1)
		h(w, r)
	}))
	t.Cleanup(ts.Close)
	s := New(setting{on: true}, nil, "test")
	s.base = ts.URL + "/api/v2/Search()"
	s.client = func() (*http.Client, error) {
		return &http.Client{Timeout: Timeout, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}, nil
	}
	return s, &n
}

func okBody(t *testing.T) http.HandlerFunc {
	b := fixture(t)
	return func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write(b) }
}

func TestParseRealPage(t *testing.T) {
	res, trunc, err := Parse(strings.NewReader(string(fixture(t))))
	if err != nil || trunc {
		t.Fatalf("err %v trunc %v", err, trunc)
	}
	if len(res) != 3 {
		t.Fatalf("got %d results", len(res))
	}
	r := res[0]
	if r.ID != "7zip" || r.Name != "7-Zip" || r.Version != "26.6.0" || r.Publisher != "Igor Pavlov" || r.Source != "choco" || r.Summary == "" {
		t.Errorf("first: %+v", r)
	}
	for _, r := range res {
		if len(r.Summary) > 200 || len(r.Name) > 128 {
			t.Errorf("not capped: %+v", r)
		}
	}
}

func TestParseDropsBadIDsAndCapsFields(t *testing.T) {
	long := strings.Repeat("é", 300)
	x := `<feed xmlns="http://www.w3.org/2005/Atom" xmlns:m="m" xmlns:d="d">
<entry><title>good</title><summary>` + long + `</summary><author><name>A` + "\t" + `B</name></author><m:properties><d:Version>1.0</d:Version></m:properties></entry>
<entry><title>-bad</title></entry>
<entry><title>bad id!</title></entry>
<entry><title>` + strings.Repeat("a", 101) + `</title></entry>
</feed>`
	res, _, err := Parse(strings.NewReader(x))
	if err != nil || len(res) != 1 {
		t.Fatalf("%v %v", res, err)
	}
	if res[0].Name != "good" || res[0].Publisher != "A B" || len(res[0].Summary) > 200 {
		t.Errorf("%+v", res[0])
	}
}

func TestParseLimits(t *testing.T) {
	var b strings.Builder
	b.WriteString(`<feed xmlns="http://www.w3.org/2005/Atom">`)
	for i := 0; i < 30; i++ {
		b.WriteString("<entry><title>p" + strconv.Itoa(i) + "</title></entry>")
	}
	b.WriteString("</feed>")
	res, trunc, err := Parse(strings.NewReader(b.String()))
	if err != nil || len(res) != MaxResults || !trunc {
		t.Errorf("count %d trunc %v err %v", len(res), trunc, err)
	}
	// A body over the size limit keeps the entries that arrived whole.
	big := `<feed xmlns="http://www.w3.org/2005/Atom"><entry><title>one</title></entry><entry><title>two</title><summary>` +
		strings.Repeat("x", MaxBody) + `</summary></entry></feed>`
	res, trunc, err = Parse(strings.NewReader(big))
	if err != nil || len(res) != 1 || !trunc {
		t.Errorf("oversized: %v %v %v", res, trunc, err)
	}
	if _, _, err = Parse(strings.NewReader("not xml <")); err == nil {
		t.Error("garbage parsed")
	}
}

func TestValidTerm(t *testing.T) {
	for _, q := range []string{"7zip", " 7zip ", "a.b_c+d:e-f g"} {
		if _, err := ValidTerm(q); err != nil {
			t.Errorf("%q: %v", q, err)
		}
	}
	for _, q := range []string{"", "a", strings.Repeat("a", 65), "-rf", "a;b", "a'b", "a&b", "a\nb", "a/b", "é é"} {
		if _, err := ValidTerm(q); err == nil {
			t.Errorf("%q accepted", q)
		}
	}
}

func TestSearchAndCache(t *testing.T) {
	var gotQuery, gotUA string
	s, n := serving(t, func(w http.ResponseWriter, r *http.Request) {
		gotQuery, gotUA = r.URL.RawQuery, r.Header.Get("User-Agent")
		okBody(t)(w, r)
	})
	r, err := s.Search(context.Background(), "u1", "7Zip")
	if err != nil || len(r.Results) != 3 || r.Via != ViaIndex || r.Disabled {
		t.Fatalf("%+v %v", r, err)
	}
	if !strings.Contains(gotQuery, "searchTerm=%277zip%27") || gotUA != "EasyRMM-pkgsearch/test" {
		t.Errorf("query %q ua %q", gotQuery, gotUA)
	}
	if _, err = s.Search(context.Background(), "u1", "7zip"); err != nil || n.Load() != 1 {
		t.Errorf("cache: calls %d err %v", n.Load(), err)
	}
	// An expired entry is fetched again.
	s.now = func() time.Time { return time.Now().Add(cacheTTL + time.Second) }
	if _, err = s.Search(context.Background(), "u1", "7zip"); err != nil || n.Load() != 2 {
		t.Errorf("expiry: calls %d err %v", n.Load(), err)
	}
}

func TestTermWithQuotesIsEscaped(t *testing.T) {
	// The term is validated first, so a quote never gets as far as the URL;
	// query() still doubles one, as the OData rule says.
	s := New(setting{on: true}, nil, "t")
	q := s.query("a'b c")
	if !strings.Contains(q, "searchTerm=%27a%27%27b+c%27") || strings.Contains(q, "a'b") {
		t.Error(q)
	}
	if _, err := s.Search(context.Background(), "u", "a'b"); err == nil {
		t.Error("a quote passed validation")
	}
}

func TestSwitchOffMakesNoCall(t *testing.T) {
	s, n := serving(t, okBody(t))
	s.settings = setting{on: false}
	r, err := s.Search(context.Background(), "u", "7zip")
	if err != nil || !r.Disabled || len(r.Results) != 0 || r.Note == "" || n.Load() != 0 {
		t.Fatalf("%+v %v calls %d", r, err, n.Load())
	}
	s.settings = setting{err: errors.New("db down")}
	if _, err = s.Search(context.Background(), "u", "7zip"); err == nil {
		t.Error("a failing setting read was taken for off")
	}
}

func TestFailuresAndStale(t *testing.T) {
	var redirect atomic.Bool
	redirect.Store(true)
	s, _ := serving(t, func(w http.ResponseWriter, r *http.Request) {
		if redirect.Load() {
			http.Redirect(w, r, "http://127.0.0.1:1/x", http.StatusFound)
			return
		}
		okBody(t)(w, r)
	})
	_, err := s.Search(context.Background(), "u", "7zip")
	if e, ok := apperr.As(err); !ok || e.Code != "search_unavailable" {
		t.Fatalf("a redirect: %v", err)
	}
	if strings.Contains(err.Error(), "127.0.0.1") {
		t.Error("the error names the address")
	}
	redirect.Store(false)
	if _, err = s.Search(context.Background(), "u", "7zip"); err != nil {
		t.Fatal(err)
	}
	// Expired and failing: the stale answer, said so.
	s.now = func() time.Time { return time.Now().Add(time.Hour) }
	redirect.Store(true)
	r, err := s.Search(context.Background(), "u", "7zip")
	if err != nil || len(r.Results) != 3 || !strings.Contains(r.Note, "last results") {
		t.Errorf("stale: %+v %v", r, err)
	}
}

func TestSlowBodyTimesOut(t *testing.T) {
	s, _ := serving(t, func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`<feed xmlns="http://www.w3.org/2005/Atom">`))
		w.(http.Flusher).Flush()
		<-r.Context().Done()
	})
	s.client = func() (*http.Client, error) { return &http.Client{Timeout: 200 * time.Millisecond}, nil }
	start := time.Now()
	if _, err := s.Search(context.Background(), "u", "slow"); err == nil || time.Since(start) > 5*time.Second {
		t.Errorf("err %v after %v", err, time.Since(start))
	}
}

func TestSingleFlight(t *testing.T) {
	release := make(chan struct{})
	s, n := serving(t, func(w http.ResponseWriter, r *http.Request) {
		<-release
		okBody(t)(w, r)
	})
	var wg sync.WaitGroup
	for i := 0; i < 5; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if _, err := s.Search(context.Background(), "u", "7zip"); err != nil {
				t.Error(err)
			}
		}()
	}
	time.Sleep(200 * time.Millisecond)
	close(release)
	wg.Wait()
	if n.Load() != 1 {
		t.Errorf("%d outbound calls for one term", n.Load())
	}
}

func TestRateLimits(t *testing.T) {
	s, _ := serving(t, okBody(t))
	// Per user: the 31st search inside a minute is refused, cached or not.
	var err error
	for i := 0; i < perUserLimit+1; i++ {
		_, err = s.Search(context.Background(), "u1", "7zip")
	}
	if e, ok := apperr.As(err); !ok || e.Code != "search_rate" || e.RetryAfter == 0 {
		t.Errorf("per user: %v", err)
	}
	// Another user is not affected.
	if _, err = s.Search(context.Background(), "u2", "7zip"); err != nil {
		t.Error(err)
	}
	// Per instance: distinct terms past the cap are refused outbound.
	s2, n2 := serving(t, okBody(t))
	var busy int
	for i := 0; i < instanceCap+10; i++ {
		_, err = s2.Search(context.Background(), "user"+strconv.Itoa(i), "term"+strconv.Itoa(i))
		if e, ok := apperr.As(err); ok && e.Code == "search_busy" {
			busy++
		}
	}
	if busy == 0 || n2.Load() > instanceCap+2 {
		t.Errorf("busy %d outbound %d", busy, n2.Load())
	}
}

func TestCacheIsBounded(t *testing.T) {
	s := New(setting{on: true}, nil, "t")
	for i := 0; i < cacheMax+20; i++ {
		s.mu.Lock()
		s.store("k"+strconv.Itoa(i), cached{at: time.Now().Add(time.Duration(i) * time.Second)})
		s.mu.Unlock()
	}
	if len(s.cache) > cacheMax {
		t.Errorf("%d entries", len(s.cache))
	}
	if _, ok := s.cache["k0"]; ok {
		t.Error("the oldest was kept")
	}
}

// The real client: a name that resolves to an address the policy refuses is
// refused before any connection, whatever the name is.
func TestPolicyClientRefusesInternalAnswers(t *testing.T) {
	for _, ip := range []string{"127.0.0.1", "10.1.2.3", "169.254.169.254", "192.168.1.1", "::1", "fe80::1"} {
		s := New(setting{on: true}, nil, "t")
		s.resolve = func(context.Context, string) ([]netip.Addr, error) { return []netip.Addr{netip.MustParseAddr(ip)}, nil }
		_, err := s.Search(context.Background(), "u", "7zip")
		if e, ok := apperr.As(err); !ok || e.Code != "search_unavailable" {
			t.Errorf("%s: %v", ip, err)
		}
	}
	// The deployment's own name is refused even if it resolves publicly.
	s := New(setting{on: true}, func() addrpolicy.Env { return addrpolicy.Env{Names: []string{Host}} }, "t")
	s.resolve = func(context.Context, string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("93.184.216.34")}, nil
	}
	if _, err := s.Search(context.Background(), "u", "7zip"); err == nil {
		t.Error("the deployment's own name was dialed")
	}
	// One internal answer among public ones refuses the name.
	s = New(setting{on: true}, nil, "t")
	s.resolve = func(context.Context, string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("93.184.216.34"), netip.MustParseAddr("127.0.0.1")}, nil
	}
	if _, err := s.Search(context.Background(), "u", "7zip"); err == nil {
		t.Error("a mixed answer was dialed")
	}
}

func TestPolicyClientNeverFollowsRedirects(t *testing.T) {
	s := New(setting{on: true}, nil, "t")
	c, err := s.policyClient()
	if err != nil {
		t.Fatal(err)
	}
	if c.Jar != nil || c.Timeout != Timeout {
		t.Error("client settings")
	}
	if err = c.CheckRedirect(nil, nil); !errors.Is(err, http.ErrUseLastResponse) {
		t.Error("redirects followed")
	}
	if c.Transport.(*http.Transport).Proxy != nil {
		t.Error("a proxy is set")
	}
}

func TestTermNotLogged(t *testing.T) {
	// The package has no logger at all: a term cannot reach a log from here.
	src, err := os.ReadFile("pkgsearch.go")
	if err != nil {
		t.Fatal(err)
	}
	for _, bad := range []string{"slog", "log.Print", "log.Fatal"} {
		if strings.Contains(string(src), bad) {
			t.Errorf("pkgsearch.go uses %s", bad)
		}
	}
}

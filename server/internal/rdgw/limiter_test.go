package rdgw

import (
	"net/http"
	"net/netip"
	"sync"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

type fakeClock struct {
	mu sync.Mutex
	t  time.Time
}

func newClock() *fakeClock { return &fakeClock{t: time.Date(2026, 12, 8, 12, 0, 0, 0, time.UTC)} }
func (c *fakeClock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}
func (c *fakeClock) Add(d time.Duration) { c.mu.Lock(); c.t = c.t.Add(d); c.mu.Unlock() }

func TestLimiterPerKeyConcurrentAndRate(t *testing.T) {
	clk := newClock()
	l := newLimiter(Limits{}, clk.Now, noObserver{})
	var rel []func()
	for i := 0; i < hvaccess.NativeLimitPreAuthPerKey; i++ {
		st, r := l.acquire("a")
		if st != 0 {
			t.Fatalf("connection %d refused with %d", i, st)
		}
		rel = append(rel, r)
	}
	if st, _ := l.acquire("a"); st != http.StatusTooManyRequests {
		t.Fatalf("fifth at once: %d", st)
	}
	if st, r := l.acquire("b"); st != 0 { // another key is not affected
		t.Fatalf("other key: %d", st)
	} else {
		r()
	}
	rel[0]()
	rel[0]() // releasing twice is harmless
	if st, r := l.acquire("a"); st != 0 {
		t.Fatalf("after a release: %d", st)
	} else {
		r()
	}
	for _, r := range rel[1:] {
		r()
	}
	// The rate: a burst of 10, then one every 3 seconds (20 a minute).
	l = newLimiter(Limits{PerKey: 1000}, clk.Now, noObserver{})
	n := 0
	for ; n < 100; n++ {
		st, r := l.acquire("c")
		if st != 0 {
			break
		}
		r()
	}
	if n != hvaccess.NativeLimitPreAuthBurst {
		t.Fatalf("burst admitted %d", n)
	}
	clk.Add(3 * time.Second)
	if st, r := l.acquire("c"); st != 0 {
		t.Fatalf("after refill: %d", st)
	} else {
		r()
	}
	if st, _ := l.acquire("c"); st != http.StatusTooManyRequests {
		t.Fatalf("no refill yet: %d", st)
	}
}

func TestLimiterServerCapAndNotice(t *testing.T) {
	clk := newClock()
	obs := newRecObserver()
	l := newLimiter(Limits{Server: 3, PerKey: 100, Burst: 100, PerKeyPerMinute: 6000}, clk.Now, obs)
	var rel []func()
	for i := 0; i < 3; i++ {
		st, r := l.acquire(AddrKey("k" + string(rune('a'+i))))
		if st != 0 {
			t.Fatal(st)
		}
		rel = append(rel, r)
	}
	for i := 0; i < 2; i++ {
		if st, _ := l.acquire("x"); st != http.StatusServiceUnavailable {
			t.Fatalf("at the cap: %d", st)
		}
	}
	if obs.saturated != 0 {
		t.Fatal("notice after two hits")
	}
	l.acquire("x")
	if obs.saturated != 1 {
		t.Fatalf("notices: %d", obs.saturated)
	}
	// Hits spread over more than the window do not add up.
	clk.Add(11 * time.Minute)
	l.acquire("x")
	clk.Add(11 * time.Minute)
	l.acquire("x")
	clk.Add(11 * time.Minute)
	l.acquire("x")
	if obs.saturated != 1 {
		t.Fatalf("notices: %d", obs.saturated)
	}
	rel[0]()
	if st, r := l.acquire("y"); st != 0 {
		t.Fatal(st)
	} else {
		r()
	}
}

func TestLimiterLockoutAndSparedKey(t *testing.T) {
	clk := newClock()
	obs := newRecObserver()
	l := newLimiter(Limits{}, clk.Now, obs)
	for i := 0; i < 9; i++ {
		l.failed("bad")
	}
	if l.lockedOut("bad") {
		t.Fatal("locked after nine")
	}
	l.failed("bad")
	if !l.lockedOut("bad") || len(obs.lockouts) != 1 {
		t.Fatalf("not locked after ten: %v", obs.lockouts)
	}
	clk.Add(9 * time.Minute)
	if !l.lockedOut("bad") {
		t.Fatal("lock ended early")
	}
	clk.Add(2 * time.Minute)
	if l.lockedOut("bad") {
		t.Fatal("lock did not end")
	}
	// Failures older than the window do not add up.
	for i := 0; i < 9; i++ {
		l.failed("slow")
	}
	clk.Add(11 * time.Minute)
	l.failed("slow")
	if l.lockedOut("slow") {
		t.Fatal("old failures counted")
	}
	// A key that redeemed a token in the last hour is never locked out.
	l.redeemed("good")
	for i := 0; i < 30; i++ {
		l.failed("good")
	}
	if l.lockedOut("good") || len(obs.lockouts) != 1 {
		t.Fatal("a key that redeemed was locked out")
	}
	// An hour later it is an ordinary key again.
	clk.Add(61 * time.Minute)
	for i := 0; i < 10; i++ {
		l.failed("good")
	}
	if !l.lockedOut("good") || len(obs.lockouts) != 2 {
		t.Fatal("not locked an hour after its last redemption")
	}
}

func TestLimiterUnknownTokensAreAggregated(t *testing.T) {
	obs := newRecObserver()
	l := newLimiter(Limits{UnknownWindow: 80 * time.Millisecond}, time.Now, obs)
	for i := 0; i < 5; i++ {
		l.unknownToken("k")
	}
	l.unknownToken("other")
	time.Sleep(300 * time.Millisecond)
	obs.mu.Lock()
	defer obs.mu.Unlock()
	if obs.unknown["k"] != 5 || obs.unknown["other"] != 1 {
		t.Fatalf("aggregated %v", obs.unknown)
	}
}

func TestLimiterForgetsIdleKeys(t *testing.T) {
	clk := newClock()
	l := newLimiter(Limits{}, clk.Now, noObserver{})
	_, r := l.acquire("idle")
	r()
	l.failed("locked")
	for i := 0; i < 10; i++ {
		l.failed("locked")
	}
	clk.Add(2 * time.Hour)
	l.acquire("new")
	l.mu.Lock()
	defer l.mu.Unlock()
	if _, ok := l.keys["idle"]; ok {
		t.Fatal("an idle key was kept")
	}
	if len(l.keys) > 2 {
		t.Fatalf("%d keys kept", len(l.keys))
	}
}

// --- the same limits through the HTTP edge ---

func TestPerKeyConnectionLimitAtTheEdge(t *testing.T) {
	s := newFakeSession()
	b, _ := okBroker(s)
	g, srv := newServer(t, fastCfg(b))
	var cs []*client
	for i := 0; i < 4; i++ {
		cs = append(cs, dial(t, srv))
	}
	_, status, err := dialTo(t, srv, hvaccess.GatewayMethod)
	if err == nil || status != http.StatusTooManyRequests {
		t.Fatalf("fifth: %v %d", err, status)
	}
	if g.Stats().Throttled != 1 {
		t.Fatal("not counted")
	}
	// Closing one frees a slot.
	_ = cs[0].c.CloseNow()
	deadline := time.Now().Add(3 * time.Second)
	for {
		c, _, err := dialTo(t, srv, hvaccess.GatewayMethod)
		if err == nil {
			_ = c
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("slot never freed")
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func TestServerCapGives503AndANotice(t *testing.T) {
	s := newFakeSession()
	b, _ := okBroker(s)
	obs := newRecObserver()
	cfg := fastCfg(b)
	cfg.Observer = obs
	cfg.Limits = Limits{Server: 2}
	_, srv := newServer(t, cfg)
	dial(t, srv)
	dial(t, srv)
	for i := 0; i < 3; i++ {
		_, status, err := dialTo(t, srv, hvaccess.GatewayMethod)
		if err == nil || status != http.StatusServiceUnavailable {
			t.Fatalf("over the cap: %v %d", err, status)
		}
	}
	obs.mu.Lock()
	defer obs.mu.Unlock()
	if obs.saturated != 1 {
		t.Fatalf("health notices: %d", obs.saturated)
	}
}

func TestLockoutAtTheEdge(t *testing.T) {
	clk := newClock()
	var spend int
	b := &fakeBroker{redeem: func(string, netip.Addr, string) (Session, error) {
		spend++
		return nil, &Denied{"unknown"}
	}}
	obs := newRecObserver()
	cfg := fastCfg(b)
	cfg.Observer = obs
	cfg.Now = clk.Now
	cfg.Limits = Limits{Burst: 1000, PerKeyPerMinute: 60000, UnknownWindow: 50 * time.Millisecond}
	g, srv := newServer(t, cfg)
	for i := 0; i < 10; i++ {
		c := dial(t, srv)
		c.send(cHandshake(2), cTunnelCreate(0x3f, 1, cookieOf(testToken)), cTunnelAuth("pc"))
		for j := 0; j < 3; j++ {
			c.recv()
		}
		c.expectGone()
	}
	// The eleventh request is a 404 with no upgrade, for ten minutes.
	r := rawGet(t, srv.URL, nil)
	if r.StatusCode != 404 {
		t.Fatalf("locked out key got %d", r.StatusCode)
	}
	obs.mu.Lock()
	if len(obs.lockouts) != 1 || obs.lockouts[0] != "127.0.0.1" {
		t.Fatalf("lockouts %v", obs.lockouts)
	}
	obs.mu.Unlock()
	time.Sleep(200 * time.Millisecond)
	obs.mu.Lock()
	if obs.unknown["127.0.0.1"] != 10 {
		t.Fatalf("unknown tokens aggregated: %v", obs.unknown)
	}
	obs.mu.Unlock()
	if spend != 10 || g.Stats().NotFound < 1 {
		t.Fatalf("redeems %d", spend)
	}
	clk.Add(11 * time.Minute)
	dial(t, srv)
}

func TestExpiredAndUsedCountTowardTheLockoutButRevokedDoesNot(t *testing.T) {
	for reason, want := range map[string]bool{
		"expired": true, "used": true, "malformed": true, "session_revoked": false, "rights_removed": false, "user_disabled": false,
	} {
		if countsAsGuess(reason) != want {
			t.Errorf("%s: %v", reason, !want)
		}
	}
}

func TestRedeemedKeyIsSparedAtTheEdge(t *testing.T) {
	clk := newClock()
	s := newFakeSession()
	okb, relay := okBroker(s)
	n := 0
	b := &fakeBroker{redeem: func(a string, ad netip.Addr, nm string) (Session, error) {
		n++
		if n == 1 {
			return okb.redeem(a, ad, nm)
		}
		return nil, &Denied{"used"}
	}}
	cfg := fastCfg(b)
	cfg.Now = clk.Now
	cfg.Limits = Limits{Burst: 1000, PerKeyPerMinute: 60000, PerKey: 100}
	_, srv := newServer(t, cfg)
	c := dial(t, srv)
	openSession(t, c, relay)
	for i := 0; i < 15; i++ {
		x := dial(t, srv)
		x.send(cHandshake(2), cTunnelCreate(0x3f, 1, cookieOf(testToken)), cTunnelAuth("pc"))
		for j := 0; j < 3; j++ {
			x.recv()
		}
	}
	if r := rawGet(t, srv.URL, nil); r.StatusCode == 404 {
		t.Fatal("a key that redeemed a token was locked out")
	}
}

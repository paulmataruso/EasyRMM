package rdgw

import (
	"net/http"
	"net/netip"
	"sync"
	"time"

	"golang.org/x/time/rate"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// AddrKey identifies a client for the limits and the same-address rule: the IPv4 address, or the IPv6 /64.
type AddrKey string

// KeyFor builds the key of an address. An invalid address gives the empty key, which is never armed.
func KeyFor(a netip.Addr) AddrKey {
	if !a.IsValid() {
		return ""
	}
	a = a.Unmap().WithZone("")
	if a.Is4() {
		return AddrKey(a.String())
	}
	p, err := a.Prefix(64)
	if err != nil {
		return ""
	}
	return AddrKey(p.String())
}

// Observer receives what the gateway itself decides. The broker audits its own denials (Redeem, Attach); these are the
// rest. Every method may be left out by passing a nil Observer. Nothing here carries a token.
type Observer interface {
	// Denied is a refusal the gateway made without the broker: reason is "malformed" or "protocol".
	Denied(key AddrKey, reason string)
	// Lockout is called once when a key is locked out after too many failed redemptions (audit rdgw.lockout).
	Lockout(key AddrKey)
	// UnknownTokens is called once per key and window with the number of unknown or malformed tokens (rdgw.unknown_token).
	UnknownTokens(key AddrKey, n int)
	// Saturated is called when the server-wide cap of pre-authentication connections was hit the notice count of times in the
	// notice window (a server health notice).
	Saturated()
}

type noObserver struct{}

func (noObserver) Denied(AddrKey, string) {}
func (noObserver) Lockout(AddrKey)        {}
func (noObserver) UnknownTokens(AddrKey, int) {
}
func (noObserver) Saturated() {}

// Limits are the pre-authentication budget (ADR-0107). A zero field takes the contract's value.
type Limits struct {
	PerKey           int
	PerKeyPerMinute  int
	Burst            int
	Server           int
	SaturationNotes  int
	SaturationWindow time.Duration
	FailedPerKey     int
	FailedWindow     time.Duration
	Lockout          time.Duration
	LockoutSpared    time.Duration
	UnknownWindow    time.Duration
}

func (l Limits) withDefaults() Limits {
	d := func(v *int, def int) {
		if *v <= 0 {
			*v = def
		}
	}
	dd := func(v *time.Duration, def time.Duration) {
		if *v <= 0 {
			*v = def
		}
	}
	d(&l.PerKey, hvaccess.NativeLimitPreAuthPerKey)
	d(&l.PerKeyPerMinute, hvaccess.NativeLimitPreAuthPerKeyPerMinute)
	d(&l.Burst, hvaccess.NativeLimitPreAuthBurst)
	d(&l.Server, hvaccess.NativeLimitPreAuthServer)
	d(&l.SaturationNotes, hvaccess.NativeLimitPreAuthSaturationNotices)
	dd(&l.SaturationWindow, hvaccess.NativeLimitPreAuthSaturationWindowMinutes*time.Minute)
	d(&l.FailedPerKey, hvaccess.NativeLimitFailedRedemptionsPerKey)
	dd(&l.FailedWindow, hvaccess.NativeLimitFailedRedemptionWindowMinutes*time.Minute)
	dd(&l.Lockout, hvaccess.NativeLimitLockoutMinutes*time.Minute)
	dd(&l.LockoutSpared, hvaccess.NativeLimitLockoutSparedMinutes*time.Minute)
	dd(&l.UnknownWindow, hvaccess.NativeLimitUnknownTokenAuditMinutes*time.Minute)
	return l
}

type keyState struct {
	conns       int
	bucket      *rate.Limiter
	fails       []time.Time
	lockedUntil time.Time
	redeemedAt  time.Time
	unknown     int
	last        time.Time
}

type limiter struct {
	mu     sync.Mutex
	cfg    Limits
	now    func() time.Time
	obs    Observer
	keys   map[AddrKey]*keyState
	server int
	sat    []time.Time
	lastGC time.Time
}

func newLimiter(cfg Limits, now func() time.Time, obs Observer) *limiter {
	return &limiter{cfg: cfg.withDefaults(), now: now, obs: obs, keys: map[AddrKey]*keyState{}}
}

func (l *limiter) state(key AddrKey, now time.Time) *keyState {
	ks := l.keys[key]
	if ks == nil {
		ks = &keyState{bucket: rate.NewLimiter(rate.Limit(float64(l.cfg.PerKeyPerMinute)/60), l.cfg.Burst)}
		l.keys[key] = ks
	}
	ks.last = now
	return ks
}

// lockedOut says whether the key is in its lockout now.
func (l *limiter) lockedOut(key AddrKey) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	ks := l.keys[key]
	return ks != nil && l.now().Before(ks.lockedUntil)
}

// acquire counts a new pre-authentication connection. It returns the HTTP status to refuse with (0 means admitted) and, when
// admitted, the release to call when the connection ends. The key's state is only made for armed requests.
func (l *limiter) acquire(key AddrKey) (int, func()) {
	var saturated bool
	l.mu.Lock()
	now := l.now()
	l.gc(now)
	if l.server >= l.cfg.Server {
		l.sat = append(trimBefore(l.sat, now.Add(-l.cfg.SaturationWindow)), now)
		if len(l.sat) >= l.cfg.SaturationNotes {
			l.sat, saturated = nil, true
		}
		l.mu.Unlock()
		if saturated {
			l.obs.Saturated()
		}
		return http.StatusServiceUnavailable, nil
	}
	ks := l.state(key, now)
	if ks.conns >= l.cfg.PerKey || !ks.bucket.AllowN(now, 1) {
		l.mu.Unlock()
		return http.StatusTooManyRequests, nil
	}
	ks.conns++
	l.server++
	l.mu.Unlock()
	var once sync.Once
	return 0, func() {
		once.Do(func() {
			l.mu.Lock()
			ks.conns--
			l.server--
			l.mu.Unlock()
		})
	}
}

// failed counts a failed redemption (a bad or unknown token, a refusal). Ten in the window lock the key out, unless it
// redeemed a token within the spared period.
func (l *limiter) failed(key AddrKey) {
	l.mu.Lock()
	now := l.now()
	ks := l.state(key, now)
	ks.fails = append(trimBefore(ks.fails, now.Add(-l.cfg.FailedWindow)), now)
	lock := false
	if len(ks.fails) >= l.cfg.FailedPerKey {
		ks.fails = nil
		if ks.redeemedAt.IsZero() || now.Sub(ks.redeemedAt) >= l.cfg.LockoutSpared {
			ks.lockedUntil = now.Add(l.cfg.Lockout)
			lock = true
		}
	}
	l.mu.Unlock()
	if lock {
		l.obs.Lockout(key)
	}
}

// redeemed records a token that worked.
func (l *limiter) redeemed(key AddrKey) {
	l.mu.Lock()
	ks := l.state(key, l.now())
	ks.redeemedAt = ks.last
	ks.fails = nil
	l.mu.Unlock()
}

// unknownToken counts an unknown or malformed token and reports the count once per window.
func (l *limiter) unknownToken(key AddrKey) {
	l.mu.Lock()
	ks := l.state(key, l.now())
	ks.unknown++
	first := ks.unknown == 1
	l.mu.Unlock()
	if !first {
		return
	}
	time.AfterFunc(l.cfg.UnknownWindow, func() {
		l.mu.Lock()
		n := ks.unknown
		ks.unknown = 0
		l.mu.Unlock()
		if n > 0 {
			l.obs.UnknownTokens(key, n)
		}
	})
}

// gc drops keys that are idle and have nothing to remember. Callers hold the lock.
func (l *limiter) gc(now time.Time) {
	if now.Sub(l.lastGC) < time.Minute {
		return
	}
	l.lastGC = now
	keep := l.cfg.LockoutSpared
	for k, ks := range l.keys {
		if ks.conns == 0 && ks.unknown == 0 && now.Sub(ks.last) > keep && now.After(ks.lockedUntil) {
			delete(l.keys, k)
		}
	}
}

func trimBefore(ts []time.Time, cut time.Time) []time.Time {
	i := 0
	for i < len(ts) && ts[i].Before(cut) {
		i++
	}
	return ts[i:]
}

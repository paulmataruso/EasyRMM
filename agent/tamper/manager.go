package tamper

import (
	"context"
	"log/slog"
	"sync"
	"sync/atomic"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Finding is one thing found changed by hand, as the report names it.
type Finding struct {
	Kind   string // an agentproto.Tamper kind
	Detail string
}

// Platform enforces the protection on this computer; nil off Windows.
type Platform interface {
	// Apply puts the protection in place or back, and returns what it found
	// undone.
	Apply(ctx context.Context) ([]Finding, error)
	// Release takes the protection away: the services' default access list,
	// the Programs & Features entry visible.
	Release(ctx context.Context) error
	// Actor names, best effort, who acted since the given time; "" if unknown.
	Actor(ctx context.Context, since time.Time) string
}

// CheckEvery is how often the protection is checked, from the heartbeat.
const CheckEvery = 3 * time.Minute

// Manager keeps the stored policy and the protection as the heartbeat says.
// It adds no loop: the heartbeat's answer drives it.
type Manager struct {
	P      Platform
	Dir    string
	Report func(ctx context.Context, r agentproto.TamperReport) error
	Log    *slog.Logger
	Now    func() time.Time
	// Async runs a check off the heartbeat; nil starts a goroutine.
	Async func(func())

	busy atomic.Bool
	mu   sync.Mutex
	last time.Time
}

func (m *Manager) now() time.Time {
	if m.Now != nil {
		return m.Now()
	}
	return time.Now()
}

func (m *Manager) logger() *slog.Logger {
	if m.Log != nil {
		return m.Log
	}
	return slog.Default()
}

// Start checks the stored policy at once, as the agent starts.
func (m *Manager) Start(ctx context.Context) {
	if m == nil || m.P == nil {
		return
	}
	if p := Load(m.Dir); p != nil && p.Enabled {
		m.kick(ctx, true)
	}
}

// Answered takes the heartbeat's policy: it stores it, clears it when it
// says off, and checks the protection when it is due. A nil policy is not an
// answer of "off": the server sends nil for a device it could not read as well
// as for one whose organization has it off, so nil means "no change, keep what
// is held" and only an explicit Enabled=false releases. Without that, a single
// failed read on the server would unlock every protected agent at once.
func (m *Manager) Answered(ctx context.Context, tp *agentproto.TamperProtection) {
	if m == nil || m.P == nil {
		return
	}
	if tp == nil {
		return
	}
	have := Load(m.Dir)
	want := FromProto(tp)
	if !want.Enabled {
		if have != nil {
			m.release(ctx)
		}
		return
	}
	changed := have == nil || !have.same(*want)
	if have != nil {
		want.Applied = have.Applied
	}
	if have == nil || *have != *want {
		if err := Save(m.Dir, *want); err != nil {
			m.logger().Error("storing the tamper protection policy failed", "error", err)
			return
		}
	}
	m.kick(ctx, changed)
}

// release takes the protection away and forgets the verifier; the policy
// file stays, for the next heartbeat, when the release failed.
func (m *Manager) release(ctx context.Context) {
	if err := m.P.Release(ctx); err != nil {
		m.logger().Error("taking the tamper protection away failed", "error", err)
		return
	}
	if err := Clear(m.Dir); err != nil {
		m.logger().Error("clearing the tamper protection policy failed", "error", err)
	}
}

// kick checks the protection now when force, or when it is due.
func (m *Manager) kick(ctx context.Context, force bool) {
	m.mu.Lock()
	due := force || m.now().Sub(m.last) >= CheckEvery
	if due {
		m.last = m.now()
	}
	m.mu.Unlock()
	if !due || !m.busy.CompareAndSwap(false, true) {
		return
	}
	run := func() {
		defer m.busy.Store(false)
		m.Enforce(ctx)
	}
	if m.Async != nil {
		m.Async(run)
		return
	}
	go run()
}

// Enforce applies the protection and reports what had been undone by hand. It
// does nothing while an uninstall code was just accepted: the removal that
// follows must find the services unlocked.
func (m *Manager) Enforce(ctx context.Context) {
	p := Load(m.Dir)
	if p == nil || !p.Enabled || Authorized(m.Dir, m.now()) {
		return
	}
	started := m.now()
	findings, err := m.P.Apply(ctx)
	if err != nil {
		m.logger().Warn("applying the tamper protection failed", "error", err)
	}
	if !p.Applied {
		if err == nil {
			p.Applied = true
			if serr := Save(m.Dir, *p); serr != nil {
				m.logger().Error("storing the tamper protection policy failed", "error", serr)
			}
		}
		return // the first application is not a change by hand
	}
	if len(findings) == 0 || m.Report == nil {
		return
	}
	actor := m.P.Actor(ctx, started.Add(-2*CheckEvery))
	for _, f := range findings {
		rctx, cancel := context.WithTimeout(ctx, 10*time.Second)
		rep := agentproto.TamperReport{Kind: f.Kind, At: m.now().UTC().Format(time.RFC3339), Detail: f.Detail, Actor: actor}
		if err := m.Report(rctx, rep); err != nil {
			m.logger().Warn("reporting a change to the agent's protection failed", "error", err, "kind", f.Kind)
		}
		cancel()
	}
}

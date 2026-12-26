package bginfo

import (
	"context"
	"errors"
	"fmt"
	"image"
	"io"
	"log/slog"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/wallpaperdesign"
)

// Console is one interactive session with a user in it: the console's, or an
// RDP session's. The name is kept from when only the console was touched.
type Console struct {
	Session uint32
	SID     string
	// IsConsole is the session at the machine's console: the one a MeshAgent
	// or Direct remote desktop shows.
	IsConsole bool
	// Remote is the session's real remote end: the address and port of the
	// TCP connection Remote Desktop accepted (not WTSClientAddress, which
	// is what the client says about itself). Zero when unknown or when the
	// session is not an RDP session.
	Remote netip.AddrPort
	// Brokered says EasyRMM's own relay made this RDP session: its Remote
	// is the local end of a connection the agent opened itself. The Manager
	// sets it; a platform never does.
	Brokered bool
	// User is who is signed in there, DOMAIN\name, "" when unknown.
	User string
}

// viewed says whether a technician is looking at the session through
// EasyRMM: the console while a MeshAgent or Direct desktop is open, an RDP
// session of the agent's own relay while one is attached. Another user's
// session is never viewed.
func viewed(p *agentproto.WallpaperPolicy, c Console) bool {
	if p == nil {
		return false
	}
	return (p.Sessions > 0 && c.IsConsole) || (p.RDPSessions > 0 && c.Brokered)
}

// Display is what the user's session reports: the picture showing
// (SPI_GETDESKWALLPAPER) and the screen's size.
type Display struct {
	Path          string
	Width, Height int
}

// ErrNotLoaded says a user's registry is not loaded: they are not signed in.
var ErrNotLoaded = errors.New("bginfo: the user's registry is not loaded")

// Platform is what the Manager needs from Windows. The Windows build and the
// tests each provide one.
type Platform interface {
	// Sessions returns every interactive session that has a user signed in
	// (the console and each RDP session, connected or disconnected), one per
	// session, saying which is the console and which came from this
	// machine; none when nobody is signed in.
	Sessions() []Console
	// Capture reads the Tracked values of a user; ErrNotLoaded when the user
	// is not signed in.
	Capture(sid string) ([]Value, error)
	// Apply writes exactly these values back: an absent one is deleted.
	Apply(sid string, values []Value) error
	// Display asks the user's session for its wallpaper and screen size.
	Display(c Console) (Display, error)
	// SetWallpaper sets the picture in the user's session, without writing
	// it to the user's profile (no SPIF_UPDATEINIFILE).
	SetWallpaper(c Console, path string) error
	// Dir is the folder the agent draws pictures in; users can read it.
	Dir() (string, error)
	// Transcoded is the path of the user's TranscodedWallpaper, "" if unknown.
	Transcoded(sid string) string
}

// Manager keeps the wallpaper of the sessions a technician is viewing while the policy is on.
type Manager struct {
	P         Platform
	StatePath string
	// Describe returns the device's own details; the Manager adds the
	// organization, site and technician from the server's answer.
	Describe func() Info
	Log      *slog.Logger
	// Designs is where an organization's own wallpaper design comes from
	// (ADR-0142); nil draws the built-in picture.
	Designs *Designs
	// Brokered returns the local ends of the connections the agent's own
	// relays hold to this computer's Remote Desktop listener. A session
	// whose remote end is one of them is one EasyRMM brokered; nil means
	// none.
	Brokered func() []netip.AddrPort
	// Quiet is how long no session must be open before the wallpaper goes
	// back (10 s); Check how often a session in progress is looked at
	// (15 s); Orphan how long a state left by a dead agent waits for the
	// server's first answer (2 min).
	Quiet, Check, Orphan time.Duration
	Now                  func() time.Time

	mu        sync.Mutex
	policy    *agentproto.WallpaperPolicy
	answered  bool
	started   time.Time
	zeroSince time.Time
	lastCheck time.Time
	// seen is what the session reported right after the agent set its
	// picture, by user: SPI_GETDESKWALLPAPER need not report it.
	seen    map[string]string
	tries   map[string]int
	lastErr string
	wake    chan struct{}
}

func (m *Manager) defaults() {
	if m.Quiet == 0 {
		m.Quiet = 10 * time.Second
	}
	if m.Check == 0 {
		m.Check = 15 * time.Second
	}
	if m.Orphan == 0 {
		m.Orphan = 2 * time.Minute
	}
	if m.Now == nil {
		m.Now = time.Now
	}
	if m.Log == nil {
		m.Log = slog.New(slog.DiscardHandler)
	}
	if m.seen == nil {
		m.seen = map[string]string{}
		m.tries = map[string]int{}
		m.wake = make(chan struct{}, 1)
		m.started = m.Now()
	}
}

// Answered tells the Manager what the server's latest answer said. nil is no
// session (or the feature off, or an older server). It returns at once.
func (m *Manager) Answered(p *agentproto.WallpaperPolicy) {
	p = p.Clean()
	m.mu.Lock()
	m.defaults()
	if p == nil && (m.policy != nil || m.zeroSince.IsZero()) {
		m.zeroSince = m.Now() // the quiet time counts from the answer
	}
	m.policy, m.answered = p, true
	m.mu.Unlock()
	m.Wake()
}

// Wake has the desktop looked at again soon. It returns at once.
func (m *Manager) Wake() {
	m.mu.Lock()
	m.defaults()
	m.mu.Unlock()
	select {
	case m.wake <- struct{}{}:
	default:
	}
}

// RestoreNow puts every saved wallpaper back at once, with no quiet time:
// the agent is being removed.
func (m *Manager) RestoreNow(ctx context.Context) {
	m.mu.Lock()
	m.defaults()
	m.policy, m.answered = nil, true
	m.zeroSince = m.Now().Add(-m.Quiet)
	m.mu.Unlock()
	m.Reconcile(ctx)
}

// Run reconciles at start and then every few seconds until ctx ends. The
// wallpaper is not put back when the agent stops: a session may still be
// open, and the next start finds the state file.
func (m *Manager) Run(ctx context.Context) {
	m.mu.Lock()
	m.defaults()
	m.mu.Unlock()
	t := time.NewTicker(3 * time.Second)
	defer t.Stop()
	for {
		m.Reconcile(ctx)
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		case <-m.wake:
		}
	}
}

// Reconcile brings the desktop in line with the server's last answer.
func (m *Manager) Reconcile(ctx context.Context) {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.defaults()
	if err := m.reconcile(ctx); err != nil {
		if s := err.Error(); s != m.lastErr {
			m.lastErr = s
			m.Log.Warn("session wallpaper", "error", err)
		}
		return
	}
	m.lastErr = ""
}

func (m *Manager) reconcile(ctx context.Context) error {
	now := m.Now()
	st, err := loadState(m.StatePath)
	if err != nil {
		return fmt.Errorf("reading the state file: %w", err)
	}
	want := m.policy != nil
	switch {
	case want:
		m.zeroSince = time.Time{}
	case m.zeroSince.IsZero():
		m.zeroSince = now
	}
	over := !want && now.Sub(m.zeroSince) >= m.Quiet
	if !m.answered {
		// A state left by an agent that died: the server's first answer
		// says whether the session is still open. If it never comes, the
		// user must not keep our picture.
		if now.Sub(m.started) < m.Orphan {
			return nil
		}
		over = true
	}
	live := m.markBrokered(m.P.Sessions())
	var show []Console
	for _, c := range live {
		if viewed(m.policy, c) {
			show = append(show, c)
		}
	}
	var firstErr error
	keep := func(err error) {
		if err != nil && firstErr == nil {
			firstErr = err
		}
	}
	for _, e := range append([]*Entry(nil), st.Entries...) {
		_, still := findLive(show, e)
		// A session that is no longer viewed, or ended, is restored; a
		// session id Windows reused for another user is not the entry's. The
		// picture is put back in the entry's own session, or else in another
		// one of the same user.
		if over || (want && !still) {
			c, ok := findLive(live, e)
			if !ok {
				c, ok = sameUser(live, e.SID)
			}
			keep(m.restore(st, e, c, ok))
		}
	}
	if !want {
		m.Designs.Release() // no session: the pictures need not stay in memory
	}
	if !want || ctx.Err() != nil {
		return firstErr
	}
	due := now.Sub(m.lastCheck) >= m.Check
	for _, c := range show {
		e := st.find(c.SID, c.Session)
		if e == nil {
			keep(m.apply(st, c))
			continue
		}
		if due || m.shown(e) != e.Shown {
			keep(m.maintain(st, e, c))
		}
	}
	if due {
		m.lastCheck = now
	}
	return firstErr
}

// findLive is the live session an entry belongs to.
func findLive(live []Console, e *Entry) (Console, bool) {
	for _, c := range live {
		if c.SID == e.SID && c.Session == e.Session {
			return c, true
		}
	}
	return Console{}, false
}

// sameUser is any live session of a user.
func sameUser(live []Console, sid string) (Console, bool) {
	for _, c := range live {
		if c.SID == sid {
			return c, true
		}
	}
	return Console{}, false
}

// key names one session for the maps that follow it.
func key(sid string, session uint32) string { return fmt.Sprintf("%s/%d", sid, session) }

// info is the picture's text for a session.
func (m *Manager) info(c Console) Info {
	var i Info
	if m.Describe != nil {
		i = m.Describe()
	}
	if p := m.policy; p != nil {
		i.Organization, i.Site, i.Technician, i.Sessions = p.Organization, p.Site, p.Technician, p.Sessions+p.RDPSessions
		i.Serial, i.Model = p.Serial, p.Model
	}
	i.User = c.User
	return i
}

// shown is the text of what the picture says apart from the uptime, which
// changes by itself and is not a reason to draw again.
func (m *Manager) shown(e *Entry) string {
	p := m.policy
	if p == nil {
		return e.Shown
	}
	s := fmt.Sprintf("%d|%s|%s|%s", p.Sessions+p.RDPSessions, p.Technician, p.Organization, p.Site)
	if d := p.Design; d != nil {
		// The design, and the facts only a design shows.
		s += fmt.Sprintf("|%s|%s|%s", d.Hash, p.Serial, p.Model)
		if l, done := m.Designs.Get(d); done && l == nil {
			s += "|built-in"
		}
	}
	return s
}

// design is the design to draw with; done is false while it is being
// fetched.
func (m *Manager) design() (*Loaded, bool) {
	if m.policy == nil {
		return nil, true
	}
	return m.Designs.Get(m.policy.Design)
}

// apply saves the user's settings, then draws and sets the picture. The state
// is written before anything changes, so a crash at any point is repaired by
// the next start.
func (m *Manager) apply(st *stateFile, c Console) error {
	if _, done := m.design(); !done {
		return nil // the design is on its way; Wake follows
	}
	dir, err := m.P.Dir()
	if err != nil {
		return err
	}
	vals, err := m.P.Capture(c.SID)
	if err != nil {
		return err
	}
	if sib := st.sibling(c.SID); sib != nil {
		// The same user in another session: their settings were saved
		// before anything changed; what is in the registry now may be ours.
		vals = sib.Values
	}
	d, err := m.P.Display(c)
	if err != nil {
		return err
	}
	if samePath(filepath.Dir(d.Path), dir) || samePath(filepath.Dir(wallpaperOf(vals)), dir) {
		// Our own picture is showing and no state says what was there
		// before; saving it as the user's would make it permanent.
		return errors.New("the agent's own picture is the wallpaper and no state file says what was there before; not changing it")
	}
	e := &Entry{SID: c.SID, Session: c.Session, Values: vals, DisplayPath: d.Path, Applied: m.Now(), Shown: m.shown(&Entry{})}
	n := safeName(c.SID) + "-" + strconv.FormatUint(uint64(c.Session), 10)
	e.OurPath = filepath.Join(dir, "session-"+n+".bmp")
	if t := m.P.Transcoded(c.SID); t != "" {
		b := filepath.Join(dir, "backup-"+n+".bin")
		if copyFile(t, b) == nil {
			e.Backup = b
		}
	}
	if err := m.draw(e, c, d.Width, d.Height); err != nil {
		return err
	}
	st.Entries = append(st.Entries, e)
	if err := st.save(m.StatePath); err != nil {
		st.drop(e)
		_ = os.Remove(e.OurPath)
		_ = os.Remove(e.Backup)
		return fmt.Errorf("writing the state file: %w", err)
	}
	if err := m.P.SetWallpaper(c, e.OurPath); err != nil {
		// The state is saved; put everything back at once.
		_ = m.restore(st, e, c, true)
		return fmt.Errorf("setting the wallpaper: %w", err)
	}
	m.seen[key(c.SID, c.Session)] = m.report(c)
	m.Log.Info("session wallpaper set", "session", c.Session)
	return nil
}

// report is what the session says it shows now.
func (m *Manager) report(c Console) string {
	d, err := m.P.Display(c)
	if err != nil {
		return ""
	}
	return d.Path
}

// picture draws for a screen size: the organization's design, or the
// built-in picture without one.
func (m *Manager) picture(c Console, w, h int) *image.RGBA {
	if l, _ := m.design(); l != nil {
		return wallpaperdesign.Render(l.Design, l.Assets, m.info(c).facts(m.Now()), max(w, MinSize), max(h, MinSize))
	}
	return Render(w, h, m.info(c))
}

// draw writes the picture for a session's screen size to the entry's file.
func (m *Manager) draw(e *Entry, c Console, w, h int) error {
	e.Shown = m.shown(&Entry{})
	tmp := e.OurPath + ".tmp"
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o644) //nolint:gosec // the user's own process must read the picture
	if err != nil {
		return err
	}
	err = WriteBMP(f, m.picture(c, w, h))
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, e.OurPath)
}

// maintain keeps our picture while the session lasts: it draws again when the
// technician changes, sets it again if Explorer replaced it (a slideshow), and
// lets go when the user chose another wallpaper.
func (m *Manager) maintain(st *stateFile, e *Entry, c Console) error {
	if e.Released {
		return nil
	}
	cur, err := m.P.Capture(e.SID)
	if err != nil {
		return err
	}
	if wp := wallpaperOf(cur); !samePath(wp, wallpaperOf(e.Values)) && !m.ours(wp) {
		e.Released = true
		m.Log.Info("session wallpaper: the user chose another wallpaper; leaving it", "session", c.Session)
		return st.save(m.StatePath)
	}
	d, err := m.P.Display(c)
	if err != nil {
		return err
	}
	_, ready := m.design()
	redraw := ready && m.shown(e) != e.Shown
	if redraw {
		if err := m.draw(e, c, d.Width, d.Height); err != nil {
			return err
		}
		if err := st.save(m.StatePath); err != nil {
			return err
		}
	}
	k := key(c.SID, c.Session)
	if redraw || m.seen[k] == "" || !samePath(d.Path, m.seen[k]) {
		if err := m.P.SetWallpaper(c, e.OurPath); err != nil {
			return fmt.Errorf("setting the wallpaper again: %w", err)
		}
		m.seen[k] = m.report(c)
	}
	return nil
}

// ours says whether a wallpaper path is one of the agent's own pictures: in
// a session of the same user Windows may name any of them.
func (m *Manager) ours(wp string) bool {
	dir, err := m.P.Dir()
	return err == nil && wp != "" && samePath(filepath.Dir(wp), dir)
}

// restore puts one user's wallpaper back exactly and forgets the entry. It is
// correct whether or not Windows wrote our picture into the user's profile:
// the saved values are written back whatever is there (unless the user chose
// something else), and the saved picture is set in the session.
func (m *Manager) restore(st *stateFile, e *Entry, c Console, haveCon bool) error {
	if !e.Released {
		cur, err := m.P.Capture(e.SID)
		switch {
		case errors.Is(err, ErrNotLoaded):
			// Signed out. Windows' own setting died with the session unless
			// it was written to the profile; the next sign-in finds the
			// entry still here and puts it right then.
			return nil
		case err != nil:
			return err
		}
		wp := wallpaperOf(cur)
		if samePath(wp, wallpaperOf(e.Values)) || m.ours(wp) {
			if err := m.P.Apply(e.SID, e.Values); err != nil {
				return fmt.Errorf("putting the settings back: %w", err)
			}
			if haveCon {
				if err := m.P.SetWallpaper(c, m.target(e)); err != nil {
					m.tries[key(e.SID, e.Session)]++
					if m.tries[key(e.SID, e.Session)] < 5 {
						return fmt.Errorf("putting the wallpaper back: %w", err)
					}
					m.Log.Error("session wallpaper: could not set the saved wallpaper; the settings are back", "error", err)
				}
			}
		}
	}
	_ = os.Remove(e.OurPath)
	if e.Backup != "" {
		_ = os.Remove(e.Backup)
	}
	st.drop(e)
	delete(m.seen, key(e.SID, e.Session))
	delete(m.tries, key(e.SID, e.Session))
	if err := st.save(m.StatePath); err != nil {
		return fmt.Errorf("writing the state file: %w", err)
	}
	m.Log.Info("session wallpaper restored", "session", e.Session)
	return nil
}

// target is the picture to set when putting things back: the one that was
// showing; if its file is gone, Windows' own rendering of it, saved before.
func (m *Manager) target(e *Entry) string {
	if e.DisplayPath == "" {
		return ""
	}
	if _, err := os.Stat(e.DisplayPath); err == nil {
		return e.DisplayPath
	}
	if t := m.P.Transcoded(e.SID); t != "" && e.Backup != "" && copyFile(e.Backup, t) == nil {
		return t
	}
	return e.DisplayPath
}

func samePath(a, b string) bool {
	return strings.EqualFold(filepath.Clean(a), filepath.Clean(b)) || a == b
}

func safeName(sid string) string {
	return strings.Map(func(r rune) rune {
		if r >= '0' && r <= '9' || r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r == '-' {
			return r
		}
		return '_'
	}, sid)
}

func copyFile(src, dst string) error {
	in, err := os.Open(src) //nolint:gosec // the user's wallpaper file, named by the user's profile
	if err != nil {
		return err
	}
	defer func() { _ = in.Close() }()
	if st, err := in.Stat(); err != nil || st.Size() > 64<<20 {
		return errors.New("bginfo: not copying a file that large")
	}
	out, err := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_TRUNC, 0o644) //nolint:gosec // the agent's own folder, or the user's Themes folder
	if err != nil {
		return err
	}
	_, err = io.Copy(out, in)
	if cerr := out.Close(); err == nil {
		err = cerr
	}
	return err
}

// markBrokered sets Brokered on the sessions whose real remote end is the
// local end of one of the agent's own relay connections. Both ends are
// facts the agent controls; what a client reports about itself is never
// used. A session of another user, or from a real remote client, has some
// other remote end and is never matched.
func (m *Manager) markBrokered(live []Console) []Console {
	if m.Brokered == nil {
		return live
	}
	mine := m.Brokered()
	if len(mine) == 0 {
		return live
	}
	for i := range live {
		c := &live[i]
		r := c.Remote
		if !r.IsValid() || c.IsConsole {
			continue
		}
		if slices.Contains(mine, netip.AddrPortFrom(r.Addr().Unmap(), r.Port())) {
			c.Brokered = true
		}
	}
	return live
}

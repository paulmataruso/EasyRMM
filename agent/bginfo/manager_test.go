package bginfo

import (
	"context"
	"errors"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

const (
	userA = "S-1-5-21-1-1-1-1001"
	userB = "S-1-5-21-1-1-1-1002"
	orig  = `C:\Users\a\Pictures\beach.jpg`
)

// fake is a Windows desktop: one registry per user and one shown picture.
type fake struct {
	t        *testing.T
	dir      string
	console  *Console
	rdp      []Console // more sessions, as RDP
	shownBy  map[uint32]string
	reg      map[string][]Value // by SID; a missing SID is "not loaded"
	shown    string
	persist  bool // SetWallpaper also writes the user's profile
	getLies  bool // Display reports the registry wallpaper, not the shown one
	setErr   error
	sets     []string
	applies  int
	transDir string
}

func newFake(t *testing.T) *fake {
	f := &fake{t: t, dir: t.TempDir(), shown: orig, reg: map[string][]Value{}}
	f.console = &Console{Session: 1, SID: userA}
	f.reg[userA] = f.original()
	return f
}

func (f *fake) original() []Value {
	return []Value{
		SZ(desktopKey, "Wallpaper", orig), SZ(desktopKey, "WallpaperStyle", "10"), SZ(desktopKey, "TileWallpaper", "0"),
		{Key: `Software\Microsoft\Windows\CurrentVersion\Explorer\Wallpapers`, Name: "BackgroundType", Present: true, Type: RegDWord, Data: []byte{2, 0, 0, 0}},
	}
}

func (f *fake) Sessions() []Console {
	var out []Console
	if f.console != nil {
		c := *f.console
		c.IsConsole = true
		out = append(out, c)
	}
	return append(out, f.rdp...)
}
func (f *fake) Capture(sid string) ([]Value, error) {
	v, ok := f.reg[sid]
	if !ok {
		return nil, ErrNotLoaded
	}
	return append([]Value(nil), v...), nil
}
func (f *fake) Apply(sid string, values []Value) error {
	if _, ok := f.reg[sid]; !ok {
		return ErrNotLoaded
	}
	f.applies++
	f.reg[sid] = append([]Value(nil), values...)
	return nil
}
func (f *fake) Display(c Console) (Display, error) {
	p := f.shown
	if v, ok := f.shownBy[c.Session]; ok {
		p = v
	}
	if f.getLies {
		p = wallpaperOf(f.reg[c.SID])
	}
	return Display{Path: p, Width: 1920, Height: 1080}, nil
}
func (f *fake) SetWallpaper(c Console, path string) error {
	if f.setErr != nil {
		return f.setErr
	}
	f.sets = append(f.sets, path)
	f.shown = path
	if f.shownBy != nil {
		f.shownBy[c.Session] = path
	}
	if f.persist {
		for i, v := range f.reg[c.SID] {
			if v.Key == desktopKey && v.Name == "Wallpaper" {
				f.reg[c.SID][i] = SZ(desktopKey, "Wallpaper", path)
			}
		}
	}
	return nil
}
func (f *fake) Dir() (string, error)         { return f.dir, nil }
func (f *fake) Transcoded(sid string) string { return f.transDir }

type rig struct {
	*Manager
	f   *fake
	now time.Time
}

func newRig(t *testing.T) *rig {
	f := newFake(t)
	r := &rig{f: f, now: time.Date(2026, 12, 10, 9, 0, 0, 0, time.UTC)}
	r.Manager = r.manager(f.dir)
	r.Brokered = func() []netip.AddrPort { return []netip.AddrPort{relayEnd} }
	return r
}

func (r *rig) manager(dir string) *Manager {
	return &Manager{P: r.f, StatePath: filepath.Join(dir, "state", "bginfo.json"), Now: func() time.Time { return r.now },
		Describe: func() Info { return Info{Hostname: "PC1", OS: "Windows 11", Addresses: []string{"10.0.0.5"}} }}
}

func (r *rig) tick(d time.Duration) {
	r.now = r.now.Add(d)
	r.Reconcile(context.Background())
}

func session(n int) *agentproto.WallpaperPolicy {
	return &agentproto.WallpaperPolicy{Sessions: n, Technician: "Ann", Organization: "Acme", Site: "HQ"}
}

func wp(f *fake, sid string) string { return wallpaperOf(f.reg[sid]) }

func TestApplyAndRestoreWhenWindowsKeepsTheProfileUntouched(t *testing.T) {
	r := newRig(t)
	r.Answered(session(1))
	r.tick(time.Second)
	if !strings.HasSuffix(r.f.shown, ".bmp") || !strings.HasPrefix(r.f.shown, r.f.dir) {
		t.Fatalf("shown %q", r.f.shown)
	}
	if _, err := os.Stat(r.f.shown); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(r.StatePath); err != nil {
		t.Fatal("the state file must exist while the picture is set")
	}
	if wp(r.f, userA) != orig {
		t.Fatal("the profile must not be touched without SPIF_UPDATEINIFILE")
	}
	r.Answered(nil)
	r.tick(5 * time.Second) // within the quiet time
	if !strings.HasSuffix(r.f.shown, ".bmp") {
		t.Fatal("restored before the quiet time was over")
	}
	r.tick(6 * time.Second)
	if r.f.shown != orig || wp(r.f, userA) != orig {
		t.Fatalf("shown %q, profile %q", r.f.shown, wp(r.f, userA))
	}
	assertClean(t, r)
}

func TestRestoreWhenWindowsWroteOurPictureToTheProfile(t *testing.T) {
	r := newRig(t)
	r.f.persist = true
	r.Answered(session(1))
	r.tick(time.Second)
	if wp(r.f, userA) == orig {
		t.Fatal("fake did not persist")
	}
	r.Answered(nil)
	r.tick(time.Second)
	r.tick(11 * time.Second)
	if wp(r.f, userA) != orig || r.f.shown != orig {
		t.Fatalf("profile %q shown %q", wp(r.f, userA), r.f.shown)
	}
	assertClean(t, r)
}

func assertClean(t *testing.T, r *rig) {
	t.Helper()
	if _, err := os.Stat(r.StatePath); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("the state file is still there: %v", err)
	}
	m, _ := filepath.Glob(filepath.Join(r.f.dir, "*.bmp"))
	if len(m) != 0 {
		t.Fatalf("pictures left: %v", m)
	}
}

func TestConcurrentSessionsRestoreOnlyAtZero(t *testing.T) {
	r := newRig(t)
	r.Answered(session(1))
	r.tick(time.Second)
	r.Answered(session(2))
	r.tick(time.Second)
	r.Answered(session(1)) // one technician left
	r.tick(time.Minute)
	if !strings.HasSuffix(r.f.shown, ".bmp") {
		t.Fatal("restored while a session was still open")
	}
	r.Answered(nil)
	r.tick(time.Second)
	r.tick(11 * time.Second)
	if r.f.shown != orig {
		t.Fatalf("shown %q", r.f.shown)
	}
}

func TestTechnicianChangeDrawsAgain(t *testing.T) {
	r := newRig(t)
	r.Answered(session(1))
	r.tick(time.Second)
	before := len(r.f.sets)
	p := session(2)
	p.Technician = "Bo"
	r.Answered(p)
	r.tick(time.Second)
	if len(r.f.sets) != before+1 {
		t.Fatalf("sets %v", r.f.sets)
	}
}

func TestAgentRestartRestoresFromTheStateFile(t *testing.T) {
	r := newRig(t)
	r.f.persist = true
	r.Answered(session(1))
	r.tick(time.Second)
	// The agent dies mid-session; a new process starts.
	r2 := &rig{f: r.f, now: r.now}
	r2.Manager = r2.manager(r.f.dir)
	r2.tick(time.Second) // no answer yet: wait
	if !strings.HasSuffix(r.f.shown, ".bmp") {
		t.Fatal("restored before the server answered")
	}
	r2.Answered(nil) // the session ended meanwhile
	r2.tick(time.Second)
	r2.tick(11 * time.Second)
	if r.f.shown != orig || wp(r.f, userA) != orig {
		t.Fatalf("shown %q profile %q", r.f.shown, wp(r.f, userA))
	}
	assertClean(t, r2)
}

func TestAgentRestartWithSessionStillOpenKeepsThePicture(t *testing.T) {
	r := newRig(t)
	r.Answered(session(1))
	r.tick(time.Second)
	r2 := &rig{f: r.f, now: r.now}
	r2.Manager = r2.manager(r.f.dir)
	r2.Answered(session(1))
	r2.tick(time.Second)
	r2.tick(time.Minute)
	if !strings.HasSuffix(r.f.shown, ".bmp") {
		t.Fatal("must keep the picture while the session lasts")
	}
	if wallpaperOf(r.f.reg[userA]) != orig {
		t.Fatal("the saved values must stay the user's own after a restart")
	}
}

func TestNoAnswerForTwoMinutesRestores(t *testing.T) {
	r := newRig(t)
	r.Answered(session(1))
	r.tick(time.Second)
	r2 := &rig{f: r.f, now: r.now}
	r2.Manager = r2.manager(r.f.dir)
	r2.tick(0)
	r2.tick(time.Minute)
	if !strings.HasSuffix(r.f.shown, ".bmp") {
		t.Fatal("restored too early")
	}
	r2.tick(90 * time.Second)
	if r.f.shown != orig {
		t.Fatalf("shown %q", r.f.shown)
	}
}

func TestUsersOwnChoiceDuringTheSessionIsLeftAlone(t *testing.T) {
	r := newRig(t)
	r.Answered(session(1))
	r.tick(time.Second)
	// The user picks another wallpaper in Settings: Windows writes the profile.
	r.f.reg[userA] = []Value{SZ(desktopKey, "Wallpaper", `C:\mine.png`)}
	r.f.shown = `C:\mine.png`
	r.tick(20 * time.Second) // a check
	r.Answered(nil)
	r.tick(time.Second)
	r.tick(11 * time.Second)
	if wp(r.f, userA) != `C:\mine.png` || r.f.shown != `C:\mine.png` {
		t.Fatalf("profile %q shown %q", wp(r.f, userA), r.f.shown)
	}
	assertClean(t, r)
}

func TestSlideshowReplacingOurPictureIsSetAgain(t *testing.T) {
	r := newRig(t)
	r.Answered(session(1))
	r.tick(time.Second)
	n := len(r.f.sets)
	r.f.shown = `C:\slides\next.jpg` // Explorer advanced the slideshow
	r.tick(20 * time.Second)
	if len(r.f.sets) != n+1 || !strings.HasSuffix(r.f.shown, ".bmp") {
		t.Fatalf("sets %v shown %q", r.f.sets, r.f.shown)
	}
}

func TestDisplayThatDoesNotReportOurPictureIsNotSetEveryCheck(t *testing.T) {
	r := newRig(t)
	r.f.getLies = true
	r.Answered(session(1))
	r.tick(time.Second)
	n := len(r.f.sets)
	r.tick(20 * time.Second)
	r.tick(20 * time.Second)
	if len(r.f.sets) != n {
		t.Fatalf("set again %d times", len(r.f.sets)-n)
	}
	r.Answered(nil)
	r.tick(time.Second)
	r.tick(11 * time.Second)
	if r.f.shown != orig {
		t.Fatalf("shown %q: a Display that lies must not block the restore", r.f.shown)
	}
}

func TestFeatureOffOrOlderServerRestores(t *testing.T) {
	r := newRig(t)
	r.Answered(session(1))
	r.tick(time.Second)
	r.Answered((&agentproto.WallpaperPolicy{Sessions: 0}))
	r.tick(time.Second)
	r.tick(11 * time.Second)
	if r.f.shown != orig {
		t.Fatalf("shown %q", r.f.shown)
	}
}

func TestNobodyAtTheConsoleDoesNothingThenAppliesWhenSomeoneArrives(t *testing.T) {
	r := newRig(t)
	r.f.console = nil
	r.Answered(session(1))
	r.tick(time.Second)
	if len(r.f.sets) != 0 {
		t.Fatal("set a wallpaper with nobody there")
	}
	r.f.console = &Console{Session: 2, SID: userA}
	r.tick(time.Second)
	if len(r.f.sets) != 1 {
		t.Fatalf("sets %v", r.f.sets)
	}
}

func TestUserSwitchRestoresTheFirstAndAppliesToTheSecond(t *testing.T) {
	r := newRig(t)
	r.f.reg[userB] = []Value{SZ(desktopKey, "Wallpaper", `C:\b.jpg`)}
	r.Answered(session(1))
	r.tick(time.Second)
	r.f.console = &Console{Session: 3, SID: userB}
	r.f.shown = `C:\b.jpg`
	r.tick(time.Second)
	st, _ := loadState(r.StatePath)
	if len(st.Entries) != 1 || st.Entries[0].SID != userB {
		t.Fatalf("entries %+v", st.Entries)
	}
	if wp(r.f, userA) != orig {
		t.Fatal("the first user's settings must be back")
	}
	if st.Entries[0].DisplayPath != `C:\b.jpg` {
		t.Fatalf("saved %q", st.Entries[0].DisplayPath)
	}
}

func TestSignedOutUserKeepsTheEntryUntilTheyReturn(t *testing.T) {
	r := newRig(t)
	r.f.persist = true
	r.Answered(session(1))
	r.tick(time.Second)
	saved := r.f.reg[userA]
	delete(r.f.reg, userA) // signed out: registry not loaded
	r.f.console = nil
	r.Answered(nil)
	r.tick(time.Second)
	r.tick(11 * time.Second)
	if _, err := os.Stat(r.StatePath); err != nil {
		t.Fatal("the entry must stay while the user's registry is not loaded")
	}
	r.f.reg[userA] = saved // back, with our picture in the profile
	r.f.console = &Console{Session: 4, SID: userA}
	r.f.shown = wp(r.f, userA)
	r.tick(time.Second)
	if wp(r.f, userA) != orig || r.f.shown != orig {
		t.Fatalf("profile %q shown %q", wp(r.f, userA), r.f.shown)
	}
	assertClean(t, r)
}

func TestFailedSetKeepsTheSavedStateUntilTheSessionEnds(t *testing.T) {
	r := newRig(t)
	r.f.setErr = errors.New("no desktop")
	r.Answered(session(1))
	r.tick(time.Second)
	r.tick(20 * time.Second)
	if wp(r.f, userA) != orig {
		t.Fatal("the profile must be the user's own")
	}
	r.f.setErr = nil
	r.Answered(nil)
	r.tick(time.Second)
	r.tick(11 * time.Second)
	if r.f.shown != orig {
		t.Fatalf("shown %q", r.f.shown)
	}
	assertClean(t, r)
}

func TestRestoreGivesUpOnTheLiveSetAfterFiveTriesButKeepsTheSettings(t *testing.T) {
	r := newRig(t)
	r.f.persist = true
	r.Answered(session(1))
	r.tick(time.Second)
	r.f.setErr = errors.New("no desktop")
	r.Answered(nil)
	for range 8 {
		r.tick(11 * time.Second)
	}
	if wp(r.f, userA) != orig {
		t.Fatalf("profile %q", wp(r.f, userA))
	}
	assertClean(t, r)
}

func TestOurOwnPictureAsTheOriginalIsNeverSaved(t *testing.T) {
	r := newRig(t)
	r.f.shown = filepath.Join(r.f.dir, "session-old.bmp")
	r.Answered(session(1))
	r.tick(time.Second)
	if len(r.f.sets) != 0 {
		t.Fatal("must not save our own picture as the user's wallpaper")
	}
}

func TestMissingOriginalFileFallsBackToTheBackupOfTheTranscodedPicture(t *testing.T) {
	r := newRig(t)
	r.f.transDir = filepath.Join(t.TempDir(), "TranscodedWallpaper")
	if err := os.WriteFile(r.f.transDir, []byte("pixels"), 0o644); err != nil {
		t.Fatal(err)
	}
	r.Answered(session(1))
	r.tick(time.Second)
	if err := os.WriteFile(r.f.transDir, []byte("ours"), 0o644); err != nil { // Windows overwrote it
		t.Fatal(err)
	}
	r.Answered(nil)
	r.tick(time.Second)
	r.tick(11 * time.Second)
	if r.f.shown != r.f.transDir {
		t.Fatalf("shown %q", r.f.shown)
	}
	if b, _ := os.ReadFile(r.f.transDir); string(b) != "pixels" {
		t.Fatalf("transcoded %q", b)
	}
}

func TestRunStopsWithContext(t *testing.T) {
	r := newRig(t)
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { r.Run(ctx); close(done) }()
	r.Answered(session(1))
	cancel()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("Run did not stop")
	}
}

func TestStateFileRoundTripAndBadFile(t *testing.T) {
	p := filepath.Join(t.TempDir(), "x", "bginfo.json")
	s := &stateFile{Entries: []*Entry{{SID: userA, Session: 1, Values: []Value{SZ("k", "n", "v")}, DisplayPath: "p"}}}
	if err := s.save(p); err != nil {
		t.Fatal(err)
	}
	got, err := loadState(p)
	if err != nil || got.find(userA, 1) == nil || got.find(userA, 1).Values[0].String() != "v" {
		t.Fatalf("%+v %v", got, err)
	}
	got.drop(got.find(userA, 1))
	if err := got.save(p); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(p); err == nil {
		t.Fatal("an empty state must remove the file")
	}
	if err := os.WriteFile(p, []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := loadState(p); err == nil {
		t.Fatal("a broken file must be an error")
	}
	r := newRig(t)
	if err := os.MkdirAll(filepath.Dir(r.StatePath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(r.StatePath, []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	r.Answered(session(1))
	r.tick(time.Second)
	if len(r.f.sets) != 0 {
		t.Fatal("must not change anything it cannot record")
	}
}

func TestValueStringAndPath(t *testing.T) {
	if (Value{}).String() != "" || SZ("k", "n", "héllo").String() != "héllo" {
		t.Fatal("string")
	}
	if wallpaperOf(nil) != "" || !samePath(`C:\A\b.JPG`, `c:\a\B.jpg`) || samePath("", "x") {
		t.Fatal("paths")
	}
	if safeName(`S-1-5/21`) != "S-1-5_21" {
		t.Fatal(safeName(`S-1-5/21`))
	}
}

func TestRestoreNowNeedsNoQuietTimeOrAnswer(t *testing.T) {
	r := newRig(t)
	r.Answered(session(1))
	r.tick(time.Second)
	r2 := &rig{f: r.f, now: r.now}
	r2.Manager = r2.manager(r.f.dir)
	r2.RestoreNow(context.Background())
	if r.f.shown != orig {
		t.Fatalf("shown %q", r.f.shown)
	}
	assertClean(t, r2)
}

// relayEnd is the local end of the agent's own relay connection to the Remote Desktop listener.
var relayEnd = netip.MustParseAddrPort("127.0.0.1:50123")

func rdpPolicy(n int) *agentproto.WallpaperPolicy {
	return &agentproto.WallpaperPolicy{RDPSessions: n, Technician: "Ann", Organization: "Acme", Site: "HQ"}
}

// twoUsers: userA is at the console, userB is in an RDP session from their own computer, userC is in one brokered by the agent's
// relay (the client is this machine).
func twoUsers(t *testing.T) *rig {
	r := newRig(t)
	userC := "S-1-5-21-1-1-1-1003"
	r.f.reg[userB] = r.f.original()
	r.f.reg[userC] = r.f.original()
	r.f.rdp = []Console{{Session: 2, SID: userB, Remote: netip.MustParseAddrPort("172.16.0.45:51000")}, {Session: 3, SID: userC, Remote: relayEnd}}
	r.f.shownBy = map[uint32]string{1: orig, 2: orig, 3: orig}
	return r
}

func TestOnlyTheViewedSessionChangesWhenUsersAreSignedIn(t *testing.T) {
	// A MeshAgent or Direct desktop: the console, and nobody else.
	r := twoUsers(t)
	r.Answered(session(1))
	r.tick(time.Second)
	if !strings.HasSuffix(r.f.shownBy[1], ".bmp") || r.f.shownBy[2] != orig || r.f.shownBy[3] != orig {
		t.Fatalf("shown %v", r.f.shownBy)
	}
	r.Answered(nil)
	r.tick(time.Second)
	r.tick(11 * time.Second)
	if r.f.shownBy[1] != orig {
		t.Fatalf("console shows %q after the session ended", r.f.shownBy[1])
	}
	assertClean(t, r)

	// A brokered RDP session: that one only, not the console and not another user's RDP session.
	r = twoUsers(t)
	r.Answered(rdpPolicy(1))
	r.tick(time.Second)
	if !strings.HasSuffix(r.f.shownBy[3], ".bmp") || r.f.shownBy[1] != orig || r.f.shownBy[2] != orig {
		t.Fatalf("shown %v", r.f.shownBy)
	}
	for _, id := range []string{userA, userB} {
		if wp(r.f, id) != orig {
			t.Fatalf("%s's profile changed", id)
		}
	}
	r.Answered(nil) // the brokered session ended
	r.tick(time.Second)
	r.tick(11 * time.Second)
	if r.f.shownBy[3] != orig {
		t.Fatalf("the RDP session shows %q after it ended", r.f.shownBy[3])
	}
	assertClean(t, r)
}

func TestBothViewedAtOnceAndEachRestoredWhenItsViewingEnds(t *testing.T) {
	r := twoUsers(t)
	r.Answered(&agentproto.WallpaperPolicy{Sessions: 1, RDPSessions: 1, Technician: "Ann"})
	r.tick(time.Second)
	if !strings.HasSuffix(r.f.shownBy[1], ".bmp") || !strings.HasSuffix(r.f.shownBy[3], ".bmp") || r.f.shownBy[2] != orig {
		t.Fatalf("shown %v", r.f.shownBy)
	}
	r.Answered(rdpPolicy(1)) // the desktop viewer left, the brokered RDP stays
	r.tick(time.Second)
	if r.f.shownBy[1] != orig || !strings.HasSuffix(r.f.shownBy[3], ".bmp") {
		t.Fatalf("shown %v", r.f.shownBy)
	}
	r.f.rdp = r.f.rdp[:1] // the brokered user signs out; its entry waits for no one
	r.Answered(nil)
	r.tick(time.Second)
	r.tick(11 * time.Second)
	assertClean(t, r)
}

func TestAnRDPSessionThatStartsWhileTheRelayIsAttachedIsDrawn(t *testing.T) {
	r := newRig(t)
	r.f.reg[userB] = r.f.original()
	r.f.shownBy = map[uint32]string{1: orig, 5: orig}
	r.Answered(rdpPolicy(1))
	r.tick(time.Second) // the relay is attached; the user has not signed in yet
	if r.f.shownBy[1] != orig {
		t.Fatalf("console shows %q", r.f.shownBy[1])
	}
	r.f.rdp = []Console{{Session: 5, SID: userB, Remote: relayEnd}}
	r.tick(time.Second)
	if !strings.HasSuffix(r.f.shownBy[5], ".bmp") {
		t.Fatalf("the new session shows %q", r.f.shownBy[5])
	}
}

func TestOnlyASessionWhoseRemoteEndIsTheRelaysOwnIsBrokered(t *testing.T) {
	// A user's own session from another computer on the relay's port, a local mstsc to 127.0.0.1 on another port, an IPv4-mapped
	// spelling of the relay's end, no remote end at all, and the console.
	r := newRig(t)
	other := netip.MustParseAddrPort("172.16.0.45:50123")
	local := netip.MustParseAddrPort("127.0.0.1:50999")
	mapped := netip.MustParseAddrPort("[::ffff:127.0.0.1]:50123")
	got := r.markBrokered([]Console{{Session: 2, Remote: other}, {Session: 3, Remote: local}, {Session: 4, Remote: mapped}, {Session: 5}, {Session: 1, IsConsole: true, Remote: relayEnd}})
	want := map[uint32]bool{4: true}
	for _, c := range got {
		if c.Brokered != want[c.Session] {
			t.Errorf("session %d: brokered %v", c.Session, c.Brokered)
		}
	}
	r.Brokered = nil
	if got := r.markBrokered([]Console{{Session: 4, Remote: relayEnd}}); got[0].Brokered {
		t.Error("brokered with no relay source")
	}
	r.Brokered = func() []netip.AddrPort { return nil }
	if got := r.markBrokered([]Console{{Session: 4, Remote: relayEnd}}); got[0].Brokered {
		t.Error("brokered with no relay open")
	}
}

func TestASessionIsLeftAloneOnceTheRelayIsGone(t *testing.T) {
	r := twoUsers(t)
	r.Brokered = func() []netip.AddrPort { return nil }
	r.Answered(rdpPolicy(1))
	r.tick(time.Second)
	if r.f.shownBy[3] != orig {
		t.Fatalf("shown %v", r.f.shownBy)
	}
}

package tamper

import (
	"context"
	"encoding/base64"
	"errors"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/argon2"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

var testSalt = []byte("0123456789abcdef")

// serverPolicy is what the server sends for a password: the verifier derived
// with the contract's parameters (t=1, m=65536, p=4, k=32), written out here
// and not through Hash, so that a drift in either shows.
func serverPolicy(password string) *agentproto.TamperProtection {
	return &agentproto.TamperProtection{
		Enabled:       true,
		UninstallHash: base64.StdEncoding.EncodeToString(argon2.IDKey([]byte(password), testSalt, 1, 65536, 4, 32)),
		Salt:          base64.StdEncoding.EncodeToString(testSalt),
		Params:        agentproto.TamperParams,
	}
}

func TestVerifyMatchesTheServersHash(t *testing.T) {
	p := FromProto(serverPolicy("correct horse"))
	if !p.Gated() {
		t.Fatal("not gated")
	}
	if err := p.Verify("correct horse"); err != nil {
		t.Errorf("right code: %v", err)
	}
	if err := p.Verify("wrong"); !errors.Is(err, ErrWrongCode) {
		t.Errorf("wrong code: %v", err)
	}
	if err := p.Verify(""); !errors.Is(err, ErrNoCode) {
		t.Errorf("missing code: %v", err)
	}
	q := *p
	q.Params = "argon2id$t=3,m=65536,p=4,k=32"
	if err := q.Verify("correct horse"); !errors.Is(err, ErrParams) {
		t.Errorf("other cost: %v", err)
	}
	q = *p
	q.Salt = "!!"
	if err := q.Verify("correct horse"); !errors.Is(err, ErrParams) {
		t.Errorf("damaged salt: %v", err)
	}
}

func TestGated(t *testing.T) {
	var nilPolicy *Policy
	for name, p := range map[string]*Policy{
		"nil":         nilPolicy,
		"off":         {Enabled: false, UninstallHash: "h", Salt: "s"},
		"no password": {Enabled: true},
	} {
		if p.Gated() {
			t.Errorf("%s is gated", name)
		}
	}
	if !(&Policy{Enabled: true, UninstallHash: "h", Salt: "s"}).Gated() {
		t.Error("a policy with a verifier is not gated")
	}
}

func TestSaveLoadClear(t *testing.T) {
	dir := t.TempDir()
	if Load(dir) != nil {
		t.Fatal("a policy from nothing")
	}
	want := *FromProto(serverPolicy("x"))
	if err := Save(dir, want); err != nil {
		t.Fatal(err)
	}
	if got := Load(dir); got == nil || *got != want {
		t.Errorf("loaded %+v", got)
	}
	if st, err := os.Stat(filepath.Join(dir, File)); err != nil || st.Mode().Perm()&0o077 != 0 && os.PathSeparator == '/' {
		t.Errorf("mode %v, %v", st, err)
	}
	if err := Authorize(dir, time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := Clear(dir); err != nil {
		t.Fatal(err)
	}
	if Load(dir) != nil || Authorized(dir, time.Now()) {
		t.Error("something kept")
	}
	if err := Clear(dir); err != nil {
		t.Errorf("clearing nothing: %v", err)
	}
	if err := os.WriteFile(filepath.Join(dir, File), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if Load(dir) != nil {
		t.Error("a damaged file was read")
	}
	if FromProto(nil) != nil {
		t.Error("nil is not nil")
	}
}

func TestAuthorization(t *testing.T) {
	dir := t.TempDir()
	now := time.Now()
	if Authorized(dir, now) {
		t.Error("authorized from nothing")
	}
	if err := Authorize(dir, now); err != nil {
		t.Fatal(err)
	}
	if !Authorized(dir, now.Add(AuthValid-time.Minute)) {
		t.Error("not authorized inside the window")
	}
	if Authorized(dir, now.Add(AuthValid+time.Minute)) {
		t.Error("authorized after the window")
	}
	if !ConsumeAuthorization(dir, now) || ConsumeAuthorization(dir, now) {
		t.Error("the note is not used up exactly once")
	}
	if err := os.WriteFile(filepath.Join(dir, AuthFile), []byte("garbage"), 0o600); err != nil {
		t.Fatal(err)
	}
	if Authorized(dir, now) {
		t.Error("garbage authorizes")
	}
}

func TestRules(t *testing.T) {
	if AdminRead != 0x2008D {
		t.Errorf("AdminRead = %#x", AdminRead)
	}
	const (
		stop         = 0x20
		changeConfig = 0x2
		del          = 0x10000
		pause        = 0x40
		writeDAC     = 0x40000
	)
	for _, bad := range []uint32{stop, changeConfig, del, pause, writeDAC} {
		if AdminRead&bad != 0 {
			t.Errorf("AdminRead holds %#x", bad)
		}
		if !ExcessRights("S-1-5-32-544", AdminRead|bad) {
			t.Errorf("%#x for Administrators is not excess", bad)
		}
	}
	if ExcessRights("S-1-5-32-544", AdminRead) || ExcessRights("S-1-5-18", 0xF01FF) {
		t.Error("what a locked service allows is excess")
	}
	if !IsAgentUninstallKey("EasyRMM Agent", "EasyRMM", 1) || IsAgentUninstallKey("EasyRMM Agent", "EasyRMM", 0) ||
		IsAgentUninstallKey("Other", "EasyRMM", 1) || IsAgentUninstallKey("EasyRMM Agent", "Other", 1) {
		t.Error("uninstall key match")
	}
}

func TestParseActor(t *testing.T) {
	ev := func(user, domain string) string {
		return "<Event><EventData><Data Name='SubjectUserSid'>S-1</Data><Data Name='SubjectUserName'>" + user +
			"</Data><Data Name='SubjectDomainName'>" + domain + "</Data></EventData></Event>"
	}
	for _, c := range []struct{ xml, want string }{
		{ev("alice", "CORP"), `CORP\alice`},
		{ev("bob", ""), "bob"},
		{ev("PC1$", "CORP"), ""},
		{ev("SYSTEM", "NT AUTHORITY"), ""},
		{"<Event/>", ""},
	} {
		if got := ParseActor(c.xml); got != c.want {
			t.Errorf("ParseActor = %q, want %q", got, c.want)
		}
	}
}

// fakePlatform records what the manager asks and answers as told.
type fakePlatform struct {
	mu       sync.Mutex
	applied  int
	released int
	findings []Finding
	err      error
}

func (f *fakePlatform) Apply(context.Context) ([]Finding, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.applied++
	return f.findings, f.err
}

func (f *fakePlatform) Release(context.Context) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.released++
	return f.err
}

func (f *fakePlatform) Actor(context.Context, time.Time) string { return `CORP\alice` }

type harness struct {
	m       *Manager
	p       *fakePlatform
	dir     string
	now     time.Time
	reports []agentproto.TamperReport
}

func newManager(t *testing.T) *harness {
	t.Helper()
	h := &harness{p: &fakePlatform{}, dir: t.TempDir(), now: time.Now()}
	h.m = &Manager{
		P: h.p, Dir: h.dir, Now: func() time.Time { return h.now }, Async: func(f func()) { f() },
		Report: func(_ context.Context, r agentproto.TamperReport) error {
			h.reports = append(h.reports, r)
			return nil
		},
	}
	return h
}

func TestAnsweredStoresTheVerifierAndAppliesOnceWithoutReporting(t *testing.T) {
	h := newManager(t)
	h.p.findings = []Finding{{Kind: agentproto.TamperProtectionReverted, Detail: "first lock"}}
	h.m.Answered(context.Background(), serverPolicy("pw"))
	p := Load(h.dir)
	if p == nil || !p.Gated() || !p.Applied || h.p.applied != 1 || len(h.reports) != 0 {
		t.Fatalf("policy %+v applied %d reports %v", p, h.p.applied, h.reports)
	}
	// A heartbeat inside the interval does not check again.
	h.m.Answered(context.Background(), serverPolicy("pw"))
	if h.p.applied != 1 {
		t.Errorf("checked %d times", h.p.applied)
	}
	// Later, what is found is a change by hand, and is reported with its actor.
	h.now = h.now.Add(CheckEvery + time.Second)
	h.m.Answered(context.Background(), serverPolicy("pw"))
	if h.p.applied != 2 || len(h.reports) != 1 {
		t.Fatalf("applied %d reports %v", h.p.applied, h.reports)
	}
	if r := h.reports[0]; r.Kind != agentproto.TamperProtectionReverted || r.Actor != `CORP\alice` || r.Detail != "first lock" ||
		!agentproto.ValidTamperKind(r.Kind) {
		t.Errorf("report %+v", r)
	}
	// A new password is stored and checked at once.
	h.m.Answered(context.Background(), serverPolicy("new"))
	if got := Load(h.dir); got.UninstallHash == p.UninstallHash || !got.Applied {
		t.Errorf("policy after a new password: %+v", got)
	}
}

func TestAnsweredOffReleasesAndForgets(t *testing.T) {
	off := &agentproto.TamperProtection{Enabled: false}
	h := newManager(t)
	h.m.Answered(context.Background(), off)
	if h.p.released != 0 {
		t.Error("released on a device that never had it")
	}
	h.m.Answered(context.Background(), serverPolicy("pw"))
	h.m.Answered(context.Background(), off)
	if h.p.released != 1 || Load(h.dir) != nil {
		t.Errorf("released %d, policy %+v", h.p.released, Load(h.dir))
	}
}

// A nil answer is "no change", not "off": the server sends nil when it could
// not read the organization's setting, so a protected agent holds its
// protection rather than unlock on a single failed read.
func TestAnsweredNilKeepsProtection(t *testing.T) {
	h := newManager(t)
	h.m.Answered(context.Background(), serverPolicy("pw"))
	h.m.Answered(context.Background(), nil)
	if h.p.released != 0 {
		t.Errorf("released on a nil answer: %d", h.p.released)
	}
	if Load(h.dir) == nil {
		t.Error("forgot the policy on a nil answer")
	}
}

func TestAnsweredOffKeepsThePolicyWhenReleaseFails(t *testing.T) {
	h := newManager(t)
	h.m.Answered(context.Background(), serverPolicy("pw"))
	h.p.err = errors.New("denied")
	h.m.Answered(context.Background(), &agentproto.TamperProtection{Enabled: false})
	if Load(h.dir) == nil {
		t.Error("forgot the policy though the release failed")
	}
}

func TestEnforceStandsDownWhileAnUninstallIsAllowed(t *testing.T) {
	h := newManager(t)
	h.m.Answered(context.Background(), serverPolicy("pw"))
	if err := Authorize(h.dir, h.now); err != nil {
		t.Fatal(err)
	}
	h.now = h.now.Add(CheckEvery + time.Second)
	h.m.Answered(context.Background(), serverPolicy("pw"))
	if h.p.applied != 1 {
		t.Errorf("locked again during an allowed uninstall: %d", h.p.applied)
	}
}

func TestStartChecksTheStoredPolicy(t *testing.T) {
	h := newManager(t)
	h.m.Start(context.Background())
	if h.p.applied != 0 {
		t.Error("applied with no policy")
	}
	if err := Save(h.dir, *FromProto(serverPolicy("pw"))); err != nil {
		t.Fatal(err)
	}
	h.m.Start(context.Background())
	if h.p.applied != 1 {
		t.Errorf("applied %d", h.p.applied)
	}
	var none *Manager
	none.Start(context.Background())
	none.Answered(context.Background(), nil)
	(&Manager{}).Answered(context.Background(), serverPolicy("pw")) // no platform: ignored
}

func TestApplyFailureIsNotAFirstApplication(t *testing.T) {
	h := newManager(t)
	h.p.err = errors.New("denied")
	h.m.Answered(context.Background(), serverPolicy("pw"))
	if Load(h.dir).Applied {
		t.Error("marked applied after a failure")
	}
}

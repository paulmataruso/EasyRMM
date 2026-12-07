package hvrelay

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// fakeAccounts is the host's account maker: it records what it made and removed, and can refuse or fail.
type fakeAccounts struct {
	mu        sync.Mutex
	created   []CreateRequest
	passwords []string // copies kept only so a test can look for them in places they must not be
	removed   [][2]string
	sweeps    []sweepCall
	refuse    string
	removeErr error
	swept     []string
	live      map[string]bool
}

type sweepCall struct {
	all  bool
	keep []string
}

func (f *fakeAccounts) Create(_ context.Context, r CreateRequest) *Refusal {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.refuse != "" {
		return refuse(f.refuse)
	}
	f.created = append(f.created, CreateRequest{User: r.User, VMID: r.VMID, Expires: r.Expires})
	f.passwords = append(f.passwords, string(r.Password))
	if f.live == nil {
		f.live = map[string]bool{}
	}
	f.live[r.User] = true
	return nil
}

func (f *fakeAccounts) Remove(_ context.Context, user, vmID string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.removed = append(f.removed, [2]string{user, vmID})
	if f.removeErr != nil {
		return f.removeErr
	}
	delete(f.live, user)
	return nil
}

func (f *fakeAccounts) Sweep(_ context.Context, all bool, keep []string) ([]string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.sweeps = append(f.sweeps, sweepCall{all, append([]string(nil), keep...)})
	return f.swept, nil
}

func (f *fakeAccounts) removedCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.removed)
}

func (f *fakeAccounts) waitRemoved(t testing.TB, n int) {
	t.Helper()
	for i := 0; i < 300; i++ {
		if f.removedCount() >= n {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("removed %d, want %d", f.removedCount(), n)
}

func tempParams() hvaccess.RelayOpenParams {
	p := params("console", winVM, "", 0)
	p.TempAccount = true
	p.HardSeconds = 3600
	return p
}

func nextFrame(t testing.TB, s *fakeStream) (hvaccess.ControlFrame, []byte) {
	t.Helper()
	m := s.next(t)
	var f hvaccess.ControlFrame
	if !m.text || json.Unmarshal(m.p, &f) != nil {
		t.Fatalf("not a control frame: %+v", m)
	}
	return f, m.p
}

func TestAccountNameAndPasswordRules(t *testing.T) {
	seen := map[string]bool{}
	for i := 0; i < 200; i++ {
		n, err := NewAccountName()
		if err != nil || !ValidAccountName(n) || !strings.HasPrefix(n, AccountPrefix) || len(n) != len(AccountPrefix)+8 {
			t.Fatalf("name %q %v", n, err)
		}
		seen[n] = true
		pw, err := NewPassword()
		if err != nil {
			t.Fatal(err)
		}
		if len(pw) < 32 || len(pw) != passwordLen || !hasAll(pw) {
			t.Fatalf("password length %d, classes %v", len(pw), hasAll(pw))
		}
		for _, c := range pw {
			if !strings.ContainsRune(pwAll, rune(c)) || c == '"' || c == '\\' {
				t.Fatalf("a character outside the alphabet: %q", c)
			}
		}
	}
	if len(seen) < 190 {
		t.Fatalf("names repeat: %d of 200 differ", len(seen))
	}
	for _, bad := range []string{"", "Administrator", "EasyRMM-C-", "EasyRMM-C-0A1B2C3D", "EasyRMM-C-0a1b2c3", "EasyRMM-C-0a1b2c3d9", "easyrmm-c-0a1b2c3d", "EasyRMM-C-0a1b2c3d\n", "x\\EasyRMM-C-0a1b2c3d"} {
		if ValidAccountName(bad) {
			t.Errorf("%q is valid", bad)
		}
	}
	// The complexity rule is checked, not assumed.
	for _, weak := range []string{strings.Repeat("a", 40), strings.Repeat("A1", 20), strings.Repeat("aA!", 14)} {
		if hasAll([]byte(weak)) {
			t.Errorf("%q passes", weak)
		}
	}
	if !hasAll([]byte("aA1!")) {
		t.Error("a complex one fails")
	}
}

// The password is in the account frame and the script's input, built by hand, and in nothing the types marshal on their own.
func TestAccountFrameAndStdinHoldThePasswordOnlyWhereTheyMust(t *testing.T) {
	pw := hvaccess.Secret("Zq9!kD3#vB7$xW2&mN5*pL8@tR4^yH6+sJ1_cF0-")
	f := accountFrame("EasyRMM-C-0a1b2c3d", pw)
	var got hvaccess.ControlFrame
	if err := json.Unmarshal(f, &got); err != nil || got.T != hvaccess.ControlAccount || got.User != "EasyRMM-C-0a1b2c3d" || !bytes.Equal(got.Password, pw) {
		t.Fatalf("%s %v", f, err)
	}
	in := scriptStdin(scriptInput{Op: "create", User: "EasyRMM-C-0a1b2c3d", VMID: winVM, Expires: expiryText(time.Date(2026, 12, 8, 1, 2, 3, 0, time.UTC))}, pw)
	var m map[string]any
	if err := json.Unmarshal(in, &m); err != nil || m["password"] != string(pw) || m["op"] != "create" || m["expires"] != "2026-12-08T01:02:03Z" {
		t.Fatalf("%s %v", in, err)
	}
	// Without a password the input has none; the Secret and the request types marshal as "***" or not at all.
	if bytes.Contains(scriptStdin(scriptInput{Op: "remove", User: "u"}, nil), []byte("password")) {
		t.Error("a remove carries a password field")
	}
	for _, v := range []any{pw, got, CreateRequest{User: "u", Password: pw}} {
		if b, _ := json.Marshal(v); bytes.Contains(b, pw) {
			t.Errorf("%T marshals the password: %s", v, b)
		}
	}
	for _, s := range []string{pw.String(), pw.GoString()} {
		if s != "***" {
			t.Error(s)
		}
	}
}

// A console opened for a temporary account: the account is made for this VM with an expiry after the session's hard end, its
// name and password go to the server in one frame before ready, and the password is in no log line.
func TestTemporaryAccountIsMadeAndSentBeforeReady(t *testing.T) {
	acc := &fakeAccounts{}
	e := winEnv(t, func(c *Config) { c.Accounts = acc })
	before := time.Now()
	res, r := e.open(tempParams())
	if r != nil || !res.Ok {
		t.Fatalf("%v %v", res, code(r))
	}
	if len(acc.created) != 1 {
		t.Fatalf("%d accounts made", len(acc.created))
	}
	c := acc.created[0]
	if !ValidAccountName(c.User) || c.VMID != winVM {
		t.Fatalf("%+v", c)
	}
	// Valid until the session's hard end plus the margin, never longer.
	if c.Expires.Before(before.Add(time.Hour+accountMargin-time.Second)) || c.Expires.After(time.Now().Add(time.Hour+accountMargin+time.Second)) {
		t.Fatalf("expires %v", c.Expires)
	}
	f, raw := nextFrame(t, e.stream)
	if f.T != hvaccess.ControlAccount || f.User != c.User || string(f.Password) != acc.passwords[0] || len(f.Password) < 32 {
		t.Fatalf("the first frame: %s", raw)
	}
	expectReady(t, e.stream)
	// Nothing in the agent's own log says the password or the token.
	if strings.Contains(e.log.String(), acc.passwords[0]) || strings.Contains(e.log.String(), "SECRET") {
		t.Fatalf("the log holds a secret: %s", e.log.String())
	}
	mustContain(t, e.log.String(), "hyper-v console account made")
	mustContain(t, e.log.String(), c.User)
	if got := e.m.liveAccounts(); len(got) != 1 || got[0] != c.User {
		t.Fatalf("live %v", got)
	}
	// The relay ends: the account and its grant are removed, for the VM, once.
	e.stream.control("close")
	e.stream.waitClosed(t)
	acc.waitRemoved(t, 1)
	if acc.removed[0] != [2]string{c.User, winVM} {
		t.Fatalf("%v", acc.removed)
	}
	waitCount(t, e.m, 0)
	mustContain(t, e.log.String(), "hyper-v console account removed")
	if strings.Contains(e.log.String(), acc.passwords[0]) {
		t.Fatal("the log holds the password")
	}
	if len(e.m.liveAccounts()) != 0 {
		t.Fatal("a removed account is still listed")
	}
}

// The clean-up runs on every way a relay can end, and only once.
func TestTemporaryAccountIsRemovedOnEveryEnd(t *testing.T) {
	ends := map[string]func(t *testing.T, e *env){
		"the server says close":             func(t *testing.T, e *env) { e.stream.control("close") },
		"the server's stream drops":         func(t *testing.T, e *env) { e.stream.Close("server_gone") },
		"the console target closes":         func(t *testing.T, e *env) { _ = e.target.conn(t).Close() },
		"no ping ever comes (the watchdog)": func(t *testing.T, e *env) {}, // the watchdog is 150 ms in this test
	}
	for name, end := range ends {
		t.Run(name, func(t *testing.T) {
			acc := &fakeAccounts{}
			e := winEnv(t, func(c *Config) { c.Accounts = acc; c.Watchdog = 150 * time.Millisecond })
			if _, r := e.open(tempParams()); r != nil {
				t.Fatal(code(r))
			}
			nextFrame(t, e.stream)
			expectReady(t, e.stream)
			end(t, e)
			acc.waitRemoved(t, 1)
			waitCount(t, e.m, 0)
			time.Sleep(50 * time.Millisecond)
			if acc.removedCount() != 1 {
				t.Fatalf("removed %d times", acc.removedCount())
			}
		})
	}
	t.Run("the hard maximum", func(t *testing.T) {
		acc := &fakeAccounts{}
		e := winEnv(t, func(c *Config) { c.Accounts = acc; c.MaxAge = 150 * time.Millisecond })
		if _, r := e.open(tempParams()); r != nil {
			t.Fatal(code(r))
		}
		acc.waitRemoved(t, 1)
		waitCount(t, e.m, 0)
	})
	t.Run("the manager closes the relay", func(t *testing.T) {
		acc := &fakeAccounts{}
		e := winEnv(t, func(c *Config) { c.Accounts = acc })
		if _, r := e.open(tempParams()); r != nil {
			t.Fatal(code(r))
		}
		e.m.Close(sid, hvaccess.CloseServerStopping)
		acc.waitRemoved(t, 1)
		waitCount(t, e.m, 0)
	})
}

// A failure while the relay is being opened removes the account made so far: the target cannot be reached, the server stream
// cannot be dialed, the account frame cannot be sent.
func TestTemporaryAccountIsRemovedWhenTheOpenFails(t *testing.T) {
	t.Run("the target does not answer", func(t *testing.T) {
		acc := &fakeAccounts{}
		e := winEnv(t, func(c *Config) { c.Accounts = acc })
		e.target.err = errors.New("refused")
		if _, r := e.open(tempParams()); code(r) != "vm_not_running" {
			t.Fatal(code(r))
		}
		acc.waitRemoved(t, 1)
		if e.m.Count() != 0 || len(e.stream.out) != 0 {
			t.Fatal("something stayed open or was sent")
		}
	})
	t.Run("the server stream cannot be dialed", func(t *testing.T) {
		acc := &fakeAccounts{}
		e := winEnv(t, func(c *Config) {
			c.Accounts = acc
			c.Dial = func(context.Context, string, []byte) (Stream, error) { return nil, errors.New("no") }
		})
		if _, r := e.open(tempParams()); code(r) != "agent_lost" {
			t.Fatal(code(r))
		}
		acc.waitRemoved(t, 1)
	})
	t.Run("the account frame cannot be written", func(t *testing.T) {
		acc := &fakeAccounts{}
		e := winEnv(t, func(c *Config) { c.Accounts = acc })
		e.stream.Close("gone")
		if _, r := e.open(tempParams()); code(r) != "agent_lost" {
			t.Fatal(code(r))
		}
		acc.waitRemoved(t, 1)
		waitCount(t, e.m, 0)
	})
}

// Each reason the host cannot make an account is refused before the target is dialed or the server called, with its own code; a
// refusal leaves nothing to clean up.
func TestFallbackReasonsAreRefusedBeforeAnythingIsOpened(t *testing.T) {
	for _, c := range []string{"account_dc", "account_denied_network", "account_no_grant", "account_refused"} {
		acc := &fakeAccounts{refuse: c}
		e := winEnv(t, func(cfg *Config) { cfg.Accounts = acc })
		if _, r := e.open(tempParams()); code(r) != c {
			t.Errorf("%s: %q", c, code(r))
		}
		if e.target.dialCount() != 0 || e.dialCount() != 0 || acc.removedCount() != 0 || e.m.Count() != 0 {
			t.Errorf("%s: dialed %d/%d, removed %d, live %d", c, e.target.dialCount(), e.dialCount(), acc.removedCount(), e.m.Count())
		}
		if _, ok := hvaccess.Refusals[c]; !ok {
			t.Errorf("%s has no sentence", c)
		}
		if msg := refuse(c).Message(); msg == "The host refused the connection." {
			t.Errorf("%s has no message", c)
		}
	}
	// No account maker at all: the same plain refusal.
	e := winEnv(t, nil)
	if _, r := e.open(tempParams()); code(r) != "account_refused" || e.target.dialCount() != 0 {
		t.Fatalf("%q", code(r))
	}
	// A temporary account is for a console only, and the hard end must be sensible.
	acc := &fakeAccounts{}
	e = winEnv(t, func(c *Config) { c.Accounts = acc })
	g := params("guest_rdp", winVM, "10.77.0.11", 0)
	g.TempAccount = true
	if _, r := e.open(g); code(r) != "bad_params" || len(acc.created) != 0 {
		t.Fatalf("%q", code(r))
	}
	p := tempParams()
	p.HardSeconds = -1
	if _, r := e.open(p); code(r) != "bad_params" {
		t.Fatalf("%q", code(r))
	}
	p.HardSeconds = hvaccess.LimitMaxHoursMax*3600 + 1
	if _, r := e.open(p); code(r) != "bad_params" {
		t.Fatalf("%q", code(r))
	}
}

// With no hard end named, the agent's own longest life (plus the margin) is the account's expiry.
func TestExpiryFallsBackToTheLongestLife(t *testing.T) {
	acc := &fakeAccounts{}
	e := winEnv(t, func(c *Config) { c.Accounts = acc; c.MaxAge = 2 * time.Hour })
	p := tempParams()
	p.HardSeconds = 0
	if _, r := e.open(p); r != nil {
		t.Fatal(code(r))
	}
	if d := time.Until(acc.created[0].Expires); d < 2*time.Hour+accountMargin-time.Minute || d > 2*time.Hour+accountMargin+time.Minute {
		t.Fatal(d)
	}
}

// The dead-man: at start everything of the agent goes; on the timer only the expired, never a running session's account.
func TestSweepAtStartAndOnTheTimer(t *testing.T) {
	acc := &fakeAccounts{swept: []string{"EasyRMM-C-00000001"}}
	e := winEnv(t, func(c *Config) { c.Accounts = acc })
	if _, r := e.open(tempParams()); r != nil {
		t.Fatal(code(r))
	}
	nextFrame(t, e.stream)
	expectReady(t, e.stream)
	e.m.Sweep(context.Background(), true)
	e.m.Sweep(context.Background(), false)
	if len(acc.sweeps) != 2 || !acc.sweeps[0].all || acc.sweeps[1].all {
		t.Fatalf("%+v", acc.sweeps)
	}
	if len(acc.sweeps[1].keep) != 1 || acc.sweeps[1].keep[0] != acc.created[0].User {
		t.Fatalf("a running session's account is not kept: %+v", acc.sweeps[1])
	}
	mustContain(t, e.log.String(), "hyper-v console account removed by the sweep")
	// A failed sweep says so without a message from Windows.
	bad := &failingSweep{}
	e2 := winEnv(t, func(c *Config) { c.Accounts = bad })
	e2.m.Sweep(context.Background(), true)
	mustContain(t, e2.log.String(), "sweep failed")
	// No account maker: a sweep does nothing.
	winEnv(t, nil).m.Sweep(context.Background(), true)
}

type failingSweep struct{ fakeAccounts }

func (*failingSweep) Sweep(context.Context, bool, []string) ([]string, error) {
	return nil, errors.New("secret message from windows")
}

// RunSweeper sweeps at once with all set and then on its timer.
func TestRunSweeperSweepsAtStart(t *testing.T) {
	acc := &fakeAccounts{}
	e := winEnv(t, func(c *Config) { c.Accounts = acc })
	e.m.RunSweeper()
	for i := 0; i < 300; i++ {
		acc.mu.Lock()
		n := len(acc.sweeps)
		acc.mu.Unlock()
		if n > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	acc.mu.Lock()
	defer acc.mu.Unlock()
	if len(acc.sweeps) == 0 || !acc.sweeps[0].all {
		t.Fatalf("%+v", acc.sweeps)
	}
}

// A removal that fails is logged without Windows' message, and leaves the account to the sweep.
func TestFailedRemovalIsLoggedWithoutDetail(t *testing.T) {
	acc := &fakeAccounts{removeErr: errors.New("the account script failed: Access is denied for EasyRMM-C-xx")}
	e := winEnv(t, func(c *Config) { c.Accounts = acc })
	if _, r := e.open(tempParams()); r != nil {
		t.Fatal(code(r))
	}
	nextFrame(t, e.stream)
	expectReady(t, e.stream)
	e.stream.control("close")
	acc.waitRemoved(t, 1)
	waitCount(t, e.m, 0)
	time.Sleep(50 * time.Millisecond)
	mustContain(t, e.log.String(), "not removed")
	if strings.Contains(e.log.String(), "Access is denied") {
		t.Fatal("Windows' message is in the log")
	}
}

// The script is fixed text: nothing of a job is put into it, it reads its input from standard input, never prints the password
// or a message of Windows, and never builds a SecureString with a cmdlet (PowerShell module logging records cmdlet parameters).
func TestAccountScriptShape(t *testing.T) {
	b, err := os.ReadFile("account.ps1")
	if err != nil {
		t.Fatal(err)
	}
	if string(b) != accountScript {
		t.Fatal("the embedded script differs from account.ps1")
	}
	s := string(b)
	for _, banned := range []string{"Invoke-Expression", "iex ", "ConvertTo-SecureString", "-AsPlainText", "Write-Host", "Write-Output", "Write-Verbose", "Write-Debug", "Start-Transcript", "$_.Exception.Message", "$Error["} {
		if strings.Contains(s, banned) {
			t.Errorf("the script uses %s", banned)
		}
	}
	for _, need := range []string{"[Console]::In.ReadToEnd()", "AppendChar", "Grant-VMConnectAccess", "Revoke-VMConnectAccess", "-AccountExpires", "-PasswordNeverExpires", "-UserMayNotChangePassword", "S-1-5-32-545", "SeDenyNetworkLogonRight", "S-1-5-113", "DomainRole"} {
		if !strings.Contains(s, need) {
			t.Errorf("the script lacks %s", need)
		}
	}
	// Never into the administrators or the Hyper-V administrators.
	for _, bad := range []string{"S-1-5-32-544", "S-1-5-32-578", "Hyper-V Administrators", "'Administrators'"} {
		for _, line := range strings.Split(s, "\n") {
			if strings.Contains(line, bad) && !strings.HasPrefix(strings.TrimSpace(line), "#") && strings.Contains(line, "Add-LocalGroupMember") {
				t.Errorf("adds the user to %s", bad)
			}
		}
	}
	if len(encodeScriptForTest(s)) > 30000 {
		t.Error("the encoded script is near the command-line limit")
	}
}

// encodeScriptForTest is the size of the script as -EncodedCommand takes it: UTF-16 doubles it and base64 adds a third.
func encodeScriptForTest(s string) string { return strings.Repeat("x", len(s)*2*4/3) }

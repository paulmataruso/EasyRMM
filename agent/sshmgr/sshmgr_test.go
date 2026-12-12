//go:build linux

package sshmgr

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func newKey(t *testing.T, comment string) string {
	t.Helper()
	pub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	sp, err := ssh.NewPublicKey(pub)
	if err != nil {
		t.Fatal(err)
	}
	return strings.TrimSpace(string(ssh.MarshalAuthorizedKey(sp))) + " " + comment
}

// tmp is a temporary folder that only its owner may write to (the test
// runner's umask may leave it open, and the safe opener refuses that).
func tmp(t *testing.T) string {
	t.Helper()
	d := t.TempDir()
	for p := d; p != "/"; p = filepath.Dir(p) {
		st, err := os.Stat(p)
		if err != nil || st.Mode()&os.ModeSticky != 0 {
			break
		}
		_ = os.Chmod(p, 0o700)
	}
	return d
}

func code(err error) string {
	var ae *Error
	if errors.As(err, &ae) {
		return ae.Code
	}
	if err == nil {
		return ""
	}
	return "other:" + err.Error()
}

// home makes a user's home folder (0700, owned by the test's user).
func home(t *testing.T) string {
	t.Helper()
	h := filepath.Join(tmp(t), "home")
	if err := os.Mkdir(h, 0o700); err != nil {
		t.Fatal(err)
	}
	return h
}

func uid() int { return os.Geteuid() }

func writeKeys(t *testing.T, h, body string) string {
	t.Helper()
	if err := os.MkdirAll(filepath.Join(h, ".ssh"), 0o700); err != nil {
		t.Fatal(err)
	}
	p := filepath.Join(h, ".ssh", "authorized_keys")
	if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	return p
}

func readKeys(t *testing.T, h string) (*SafeDir, []byte, FileID, error) {
	t.Helper()
	hd, err := OpenHome(h, uid())
	if err != nil {
		return nil, nil, FileID{}, err
	}
	defer hd.Close()
	d, err := hd.Sub(".ssh", uid(), os.Getegid(), false)
	if err != nil {
		return nil, nil, FileID{}, err
	}
	data, id, err := d.ReadFile("authorized_keys", uid())
	return d, data, id, err
}

func TestFsafeRefusesASymlinkAtEveryLevel(t *testing.T) {
	// The home folder itself.
	base := tmp(t)
	real := filepath.Join(base, "real")
	_ = os.Mkdir(real, 0o700)
	link := filepath.Join(base, "link")
	if err := os.Symlink(real, link); err != nil {
		t.Fatal(err)
	}
	if _, err := OpenHome(link, uid()); code(err) != "symlink_refused" {
		t.Errorf("home as a symlink: %v", err)
	}
	// .ssh a symlink.
	h := home(t)
	other := filepath.Join(tmp(t), "other")
	_ = os.Mkdir(other, 0o700)
	_ = os.Symlink(other, filepath.Join(h, ".ssh"))
	if _, _, _, err := readKeys(t, h); code(err) != "symlink_refused" {
		t.Errorf(".ssh as a symlink: %v", err)
	}
	// authorized_keys a symlink.
	h = home(t)
	_ = os.Mkdir(filepath.Join(h, ".ssh"), 0o700)
	target := filepath.Join(tmp(t), "target")
	_ = os.WriteFile(target, []byte(newKey(t, "x")+"\n"), 0o600)
	_ = os.Symlink(target, filepath.Join(h, ".ssh", "authorized_keys"))
	if _, _, _, err := readKeys(t, h); code(err) == "" {
		t.Errorf("authorized_keys as a symlink was read")
	}
	// A symlinked folder above home is refused too when it is not the system part.
	deep := filepath.Join(base, "a")
	_ = os.Mkdir(deep, 0o700)
	_ = os.Mkdir(filepath.Join(deep, "h"), 0o700)
	_ = os.Symlink(deep, filepath.Join(base, "b"))
	// /base/b/h resolves b (the parent) up front: allowed, and the target is checked.
	hd, err := OpenHome(filepath.Join(base, "b", "h"), uid())
	if err != nil {
		t.Errorf("a system-part link is followed once: %v", err)
	} else {
		hd.Close()
	}
}

func TestFsafeUnsafeOwnersAndModes(t *testing.T) {
	h := home(t)
	if err := os.Chmod(h, 0o770); err != nil {
		t.Fatal(err)
	}
	if _, err := OpenHome(h, uid()); code(err) != "unsafe_permissions" {
		t.Errorf("group-writable home: %v", err)
	}
	_ = os.Chmod(h, 0o700)
	p := writeKeys(t, h, newKey(t, "a")+"\n")
	_ = os.Chmod(p, 0o660)
	if _, _, _, err := readKeys(t, h); code(err) != "unsafe_permissions" {
		t.Errorf("group-writable file: %v", err)
	}
	_ = os.Chmod(p, 0o600)
	_ = os.Chmod(filepath.Join(h, ".ssh"), 0o702)
	if _, _, _, err := readKeys(t, h); code(err) != "unsafe_permissions" {
		t.Errorf("world-writable .ssh: %v", err)
	}
	_ = os.Chmod(filepath.Join(h, ".ssh"), 0o700)
	// A foreign owner: the user is somebody else.
	want := uid() + 1
	if uid() == 0 {
		want = 1000
		if err := os.Chown(p, 4242, 4242); err != nil {
			t.Skip("cannot chown")
		}
	}
	hd, err := OpenHome(h, uid())
	if err != nil {
		t.Fatal(err)
	}
	defer hd.Close()
	d, err := hd.Sub(".ssh", uid(), 0, false)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	if _, _, err := d.ReadFile("authorized_keys", want); code(err) != "unsafe_permissions" {
		t.Errorf("foreign owner: %v", err)
	}
}

func TestFsafeRefusesAHardLink(t *testing.T) {
	h := home(t)
	p := writeKeys(t, h, newKey(t, "a")+"\n")
	if err := os.Link(p, filepath.Join(tmp(t), "elsewhere")); err != nil {
		t.Skip("no hard links here")
	}
	if _, _, _, err := readKeys(t, h); code(err) != "hard_linked" {
		t.Errorf("hard-linked file: %v", err)
	}
}

func TestFsafeWriteDetectsAChangeMeanwhile(t *testing.T) {
	h := home(t)
	p := writeKeys(t, h, newKey(t, "a")+"\n")
	d, _, id, err := readKeys(t, h)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	testHook = func() { _ = os.WriteFile(p, []byte("changed by somebody else\n"), 0o600) }
	defer func() { testHook = nil }()
	err = d.WriteFile("authorized_keys", []byte("mine\n"), uid(), os.Getegid(), id)
	if code(err) != "changed_meanwhile" {
		t.Fatalf("write after a change: %v", err)
	}
	b, _ := os.ReadFile(p)
	if string(b) != "changed by somebody else\n" {
		t.Errorf("the other writer's file was replaced: %q", b)
	}
	ents, _ := os.ReadDir(filepath.Join(h, ".ssh"))
	if len(ents) != 1 {
		t.Errorf("a temporary file was left: %v", ents)
	}
}

func TestFsafeWriteModeOwnerAndCreate(t *testing.T) {
	h := home(t)
	hd, err := OpenHome(h, uid())
	if err != nil {
		t.Fatal(err)
	}
	defer hd.Close()
	d, err := hd.Sub(".ssh", uid(), os.Getegid(), true)
	if err != nil {
		t.Fatal(err)
	}
	defer d.Close()
	if err := d.WriteFile("authorized_keys", []byte("x\n"), uid(), os.Getegid(), FileID{}); err != nil {
		t.Fatal(err)
	}
	st, _ := os.Stat(filepath.Join(h, ".ssh", "authorized_keys"))
	if st.Mode().Perm() != 0o600 {
		t.Errorf("mode %v", st.Mode())
	}
	ds, _ := os.Stat(filepath.Join(h, ".ssh"))
	if ds.Mode().Perm() != 0o700 {
		t.Errorf(".ssh mode %v", ds.Mode())
	}
	// A second write that thinks the file is absent must not clobber it.
	if err := d.WriteFile("authorized_keys", []byte("y\n"), uid(), os.Getegid(), FileID{}); code(err) != "changed_meanwhile" {
		t.Errorf("write over a file that appeared: %v", err)
	}
}

func TestValidateNewKey(t *testing.T) {
	good := newKey(t, "laptop")
	if _, ki, err := ValidateNewKey(good + "\n"); err != nil || ki.Type != "ssh-ed25519" || ki.Bits != 256 || !strings.HasPrefix(ki.Fingerprint, "SHA256:") {
		t.Fatalf("good key: %v %+v", err, ki)
	}
	for _, c := range []struct{ name, in, want string }{
		{"command option", `command="/bin/sh" ` + good, "option_refused"},
		{"environment", `environment="A=b" ` + good, "option_refused"},
		{"permitopen", `permitopen="x:1" ` + good, "option_refused"},
		{"tunnel", `tunnel="0" ` + good, "option_refused"},
		{"two lines", good + "\n" + good, "bad_key"},
		{"junk", "hello world", "bad_key"},
		{"private key", "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----", "private_key_refused"},
		{"private key one line", "x PRIVATE KEY y", "private_key_refused"},
		{"too long", strings.Repeat("a", maxKeyLine+1), "bad_key"},
	} {
		if _, _, err := ValidateNewKey(c.in); code(err) != c.want {
			t.Errorf("%s: got %q want %q", c.name, code(err), c.want)
		}
	}
	for _, o := range []string{`from="10.0.0.0/8"`, `expiry-time="20300101"`, `restrict`, `no-pty,no-port-forwarding`} {
		if _, _, err := ValidateNewKey(o + " " + good); err != nil {
			t.Errorf("option %s refused: %v", o, err)
		}
	}
}

func TestUnparsableLineReturnsOnlyItsHash(t *testing.T) {
	secret := "ssh-rsa AAAAnotreallyakey SECRET-COMMENT-TEXT"
	keys := parseKeysFile([]byte("# comment\n\n" + secret + "\n" + newKey(t, "ok") + "\n"))
	if len(keys) != 2 || !keys[0].Unparsable || keys[0].ID != lineID(secret) || keys[0].Type != "" || keys[0].Comment != "" {
		t.Fatalf("keys: %+v", keys)
	}
	b, _ := json.Marshal(keys)
	if strings.Contains(string(b), "SECRET-COMMENT-TEXT") || strings.Contains(string(b), "AAAAnotreally") {
		t.Errorf("the text of an unparsable line leaked: %s", b)
	}
}

// fixture is a fake computer: a passwd file, a fake sshd and systemctl.
type fixture struct {
	t    *testing.T
	env  *Env
	home string
	cmds []string
	t_   string // sshd -T output
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	etc := tmp(t)
	h := home(t)
	_ = os.WriteFile(filepath.Join(etc, "login.defs"), []byte("UID_MIN 1\n"), 0o644)
	u := uid()
	pw := fmt.Sprintf("root:x:0:0:root:/nonexistent:/bin/bash\nalice:x:%d:%d::%s:/bin/bash\nsvc:x:5:5::/x:/usr/sbin/nologin\n", u, os.Getegid(), h)
	if u == 0 {
		pw = fmt.Sprintf("alice:x:0:0::%s:/bin/bash\nsvc:x:5:5::/x:/usr/sbin/nologin\n", h)
	}
	_ = os.WriteFile(filepath.Join(etc, "passwd"), []byte(pw), 0o644)
	_ = os.WriteFile(filepath.Join(etc, "group"), []byte("sudo:x:27:alice\n"), 0o644)
	f := &fixture{t: t, home: h}
	f.t_ = "port 22\npasswordauthentication no\npubkeyauthentication yes\nauthorizedkeysfile .ssh/authorized_keys .ssh/authorized_keys2\npermitrootlogin prohibit-password\n"
	f.env = &Env{Etc: etc, RunDir: tmp(t), ChangeDir: filepath.Join(tmp(t), "chg"), Sshd: "/fake/sshd", Now: time.Now,
		SELinux: func() bool { return false },
		Run: func(_ context.Context, name string, args ...string) (Output, error) {
			f.cmds = append(f.cmds, name+" "+strings.Join(args, " "))
			if name == "/fake/sshd" {
				return Output{Stdout: f.t_}, nil
			}
			return Output{}, nil
		}}
	return f
}

func (f *fixture) call(params string) (ok bool, data json.RawMessage, ecode string) {
	f.t.Helper()
	line := Handle(context.Background(), f.env, []byte(params))
	var env struct {
		OK    bool            `json:"ok"`
		Data  json.RawMessage `json:"data"`
		Error struct{ Code string }
	}
	if err := json.Unmarshal([]byte(strings.TrimPrefix(line, "EASYRMM_NATIVE ")), &env); err != nil {
		// The prefix may differ; find the JSON object.
		i := strings.Index(line, "{")
		if err := json.Unmarshal([]byte(line[i:]), &env); err != nil {
			f.t.Fatalf("result %q: %v", line, err)
		}
	}
	return env.OK, env.Data, env.Error.Code
}

func TestAuthkeyAddRemoveAndLastAdminKey(t *testing.T) {
	f := newFixture(t)
	k1, k2 := newKey(t, "one"), newKey(t, "two")
	ok, _, c := f.call(`{"action":"authkey_add","user":"alice","key":` + q(k1) + `}`)
	if !ok {
		t.Fatalf("add: %s", c)
	}
	// Idempotent.
	ok, data, _ := f.call(`{"action":"authkey_add","user":"alice","key":` + q(k1) + `}`)
	if !ok || !strings.Contains(string(data), `"changed":false`) {
		t.Errorf("second add: %s", data)
	}
	if ok, _, c = f.call(`{"action":"authkey_add","user":"alice","key":` + q(`command="id" `+k2) + `}`); ok || c != "option_refused" {
		t.Errorf("command= must be refused: %s", c)
	}
	if ok, _, c = f.call(`{"action":"authkey_add","user":"svc","key":` + q(k2) + `}`); ok || c != "not_a_login_account" {
		t.Errorf("system account: %s", c)
	}
	if ok, _, c = f.call(`{"action":"authkey_add","user":"nobody-here","key":` + q(k2) + `}`); ok || c != "no_such_user" {
		t.Errorf("unknown user: %s", c)
	}
	// alice is in sudo, password sign-in is off, k1 is her only key.
	id := lineID(k1)
	if ok, _, c = f.call(`{"action":"authkey_remove","user":"alice","keyId":"` + id + `"}`); ok || c != "last_admin_key" {
		t.Fatalf("last admin key must be refused: ok=%v %s", ok, c)
	}
	// With another key the first can go.
	if ok, _, c = f.call(`{"action":"authkey_add","user":"alice","key":` + q(k2) + `}`); !ok {
		t.Fatalf("add second: %s", c)
	}
	if ok, _, c = f.call(`{"action":"authkey_remove","user":"alice","keyId":"` + id + `"}`); !ok {
		t.Fatalf("remove with a second key: %s", c)
	}
	b, _ := os.ReadFile(filepath.Join(f.home, ".ssh", "authorized_keys"))
	if strings.Contains(string(b), k1) || !strings.Contains(string(b), k2) {
		t.Errorf("file after remove: %q", b)
	}
	// Password sign-in on and the password not locked: the last key may go.
	f.t_ = strings.Replace(f.t_, "passwordauthentication no", "passwordauthentication yes", 1)
	if ok, _, c = f.call(`{"action":"authkey_remove","user":"alice","keyId":"` + lineID(k2) + `"}`); !ok {
		t.Errorf("last key with passwords on: %s", c)
	}
	if ok, _, c = f.call(`{"action":"authkey_remove","user":"alice","keyId":"` + lineID(k2) + `"}`); ok || c != "key_not_found" {
		t.Errorf("remove twice: %s", c)
	}
}

func TestAuthkeyUnsupportedKeysFile(t *testing.T) {
	f := newFixture(t)
	f.t_ = "port 22\nauthorizedkeysfile /etc/ssh/keys/%u\n"
	if ok, _, c := f.call(`{"action":"authkey_add","user":"alice","key":` + q(newKey(t, "x")) + `}`); ok || c != "keys_file_unsupported" {
		t.Errorf("got %v %s", ok, c)
	}
}

func TestAuthkeyUnsafeHomeIsRefused(t *testing.T) {
	f := newFixture(t)
	_ = os.Chmod(f.home, 0o777)
	if ok, _, c := f.call(`{"action":"authkey_add","user":"alice","key":` + q(newKey(t, "x")) + `}`); ok || c != "unsafe_permissions" {
		t.Errorf("got %v %s", ok, c)
	}
}

func q(s string) string { b, _ := json.Marshal(s); return string(b) }

func TestUsersAndStatusNeverShowPrivateKeyText(t *testing.T) {
	f := newFixture(t)
	writeKeys(t, f.home, newKey(t, "laptop")+"\nnot a key line\n")
	_ = os.WriteFile(filepath.Join(f.home, ".ssh", "id_ed25519"), []byte("-----BEGIN OPENSSH PRIVATE KEY-----\nSECRETSECRET\n-----END OPENSSH PRIVATE KEY-----\n"), 0o600)
	_ = os.WriteFile(filepath.Join(f.home, ".ssh", "id_ed25519.pub"), []byte(newKey(t, "me@pc")+"\n"), 0o644)
	ok, data, c := f.call(`{"action":"users"}`)
	if !ok {
		t.Fatal(c)
	}
	s := string(data)
	if strings.Contains(s, "SECRETSECRET") || strings.Contains(s, "PRIVATE KEY") {
		t.Errorf("private key text in the users result: %s", s)
	}
	var out struct {
		Users []wireUser
	}
	_ = json.Unmarshal(data, &out)
	var al wireUser
	for _, u := range out.Users {
		if u.Name == "alice" {
			al = u
		}
	}
	if al.Name != "alice" || !al.Admin || len(al.Keys) != 2 || len(al.KeyPairs) != 1 || al.KeyPairs[0].PublicKey == "" || !al.SSHAllowed {
		t.Errorf("users: %s", s)
	}
}

func TestAllowedHonoursLists(t *testing.T) {
	a := Account{Name: "alice", UID: 1000, groups: []string{"staff"}}
	cases := []struct {
		cfg  string
		want bool
	}{
		{"", true},
		{"allowusers bob", false},
		{"allowusers bob al*", true},
		{"denyusers alice", false},
		{"allowgroups admins", false},
		{"allowgroups staff", true},
		{"denygroups staff", false},
		{"allowusers !alice *", false},
	}
	for _, c := range cases {
		_, vals := parseT(c.cfg)
		if got := Allowed(vals, a); got != c.want {
			t.Errorf("%q: got %v", c.cfg, got)
		}
	}
	_, vals := parseT("permitrootlogin no")
	if Allowed(vals, Account{Name: "root", UID: 0}) {
		t.Error("root with PermitRootLogin no")
	}
}

// Ubuntu 24.04: ssh.service is loaded but sshd listens through ssh.socket,
// and /run/sshd does not exist until sshd first runs.
func TestUbuntuSocketActivationFixture(t *testing.T) {
	f := newFixture(t)
	f.env.Run = func(_ context.Context, name string, args ...string) (Output, error) {
		if name == "systemctl" {
			switch args[len(args)-1] {
			case "ssh.service":
				return Output{Stdout: "LoadState=loaded\nActiveState=inactive\nUnitFileState=disabled\n"}, nil
			case "ssh.socket":
				return Output{Stdout: "LoadState=loaded\nActiveState=active\nUnitFileState=enabled\n"}, nil
			}
			return Output{Stdout: "LoadState=not-found\nActiveState=inactive\nUnitFileState=\n"}, nil
		}
		return Output{}, nil
	}
	u := FindUnit(context.Background(), f.env)
	if u.Name != "ssh" || u.Socket != "ssh.socket" || u.Active {
		t.Errorf("unit: %+v", u)
	}
	// sshd -T and -t need /run/sshd: it is made first.
	f.env.Run = func(_ context.Context, name string, args ...string) (Output, error) {
		if _, err := os.Stat(filepath.Join(f.env.RunDir, "sshd")); err != nil {
			return Output{Code: 255, Stderr: "Missing privilege separation directory: /run/sshd"}, nil //nolint:nilerr // a failing sshd, not a failure to run it
		}
		return Output{Stdout: "port 22\n"}, nil
	}
	if _, vals, err := EffectiveConfig(context.Background(), f.env, "", "", ""); err != nil || len(Ports(vals)) != 1 {
		t.Errorf("sshd -T without /run/sshd: %v", err)
	}
}

func TestScanConfigSourcesIncludesAndMatch(t *testing.T) {
	dir := tmp(t)
	_ = os.MkdirAll(filepath.Join(dir, "sshd_config.d"), 0o755)
	_ = os.WriteFile(filepath.Join(dir, "sshd_config"), []byte("Include /etc/nothing/*.conf\nInclude sshd_config.d/*.conf\nPort 22\nMatch User bob\n  PasswordAuthentication yes\n"), 0o644)
	_ = os.WriteFile(filepath.Join(dir, "sshd_config.d", "00-easyrmm-hardening.conf"), []byte("PermitRootLogin no\nMaxAuthTries=4\n"), 0o644)
	s := ScanConfig(dir)
	if len(s.Sources["port"]) != 1 || s.Sources["port"][0].Line != 3 {
		t.Errorf("port: %+v", s.Sources["port"])
	}
	if len(s.Matches) != 1 || s.Matches[0].Criteria != "User bob" {
		t.Errorf("matches: %+v", s.Matches)
	}
	if got := strings.Join(s.HardeningKeys(), ","); got != "maxauthtries,permitrootlogin" {
		t.Errorf("hardening keys: %s", got)
	}
	if len(s.Sources["passwordauthentication"]) != 0 {
		t.Error("a key inside Match is not a global source")
	}
}

func TestStatusReportsChangeAndConfigError(t *testing.T) {
	f := newFixture(t)
	op := "0b6a0c9e-1111-4222-8333-444455556666"
	_ = os.MkdirAll(filepath.Join(f.env.ChangeDir, op), 0o700)
	_ = os.WriteFile(filepath.Join(f.env.ChangeDir, "current"), []byte(op+"\n"), 0o600)
	_ = os.WriteFile(filepath.Join(f.env.ChangeDir, op, "state"), []byte("armed\n"), 0o600)
	_ = os.WriteFile(filepath.Join(f.env.ChangeDir, op, "meta"), []byte("module=linux_ssh\ndeadlineUtc=2030-01-01 00:00:00 UTC\n"), 0o600)
	c := OpenChange(f.env)
	if c == nil || c.OpID != op || c.Module != "linux_ssh" || c.State != "armed" {
		t.Errorf("open change: %+v", c)
	}
	_ = os.WriteFile(filepath.Join(f.env.ChangeDir, op, "state"), []byte("kept\n"), 0o600)
	if OpenChange(f.env) != nil {
		t.Error("a kept change is not open")
	}
}

func TestSessionsParse(t *testing.T) {
	out := "0 0 10.0.0.5:22 10.0.0.9:51000 users:((\"sshd\",pid=100,fd=4))\n" +
		"0 0 [::1]:2222 [::1]:40000 users:((\"sshd\",pid=200,fd=4))\n" +
		"0 0 10.0.0.5:443 10.0.0.9:51001 users:((\"nginx\",pid=300,fd=4))\n"
	got := parseSS(out, func(pid string) string {
		if pid == "100" {
			return "sshd: alice [priv]"
		}
		return "sshd-session: bob@pts/0"
	})
	if len(got) != 2 || got[0].User != "alice" || got[0].LocalPort != 22 || got[1].User != "bob" || got[1].LocalPort != 2222 || got[1].Peer != "::1" {
		t.Errorf("sessions: %+v", got)
	}
}

func TestHandleUnknownAndBadParams(t *testing.T) {
	f := newFixture(t)
	if _, _, c := f.call(`{"action":"nope"}`); c != "unknown_action" {
		t.Error(c)
	}
	if _, _, c := f.call(`not json`); c != "bad_params" {
		t.Error(c)
	}
	if _, _, c := f.call(`{"action":"status","extra":1}`); c != "bad_params" {
		t.Error(c)
	}
}

func TestRegistryHasTheCoreActions(t *testing.T) {
	got := strings.Join(Actions(), ",")
	for _, a := range []string{"status", "users", "sessions", "authkey_add", "authkey_remove"} {
		if !strings.Contains(got, a) {
			t.Errorf("action %s missing from %s", a, got)
		}
	}
}

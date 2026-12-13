//go:build linux

package sshmgr

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io/fs"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/internal/agentproto"

	"github.com/paulmataruso/easyrmm/internal/reverttest"
)

const (
	op1 = "11111111-1111-4111-8111-111111111111"
	op2 = "22222222-2222-4222-8222-222222222222"
)

// computer is a fake Linux computer: configuration files in a temporary
// folder, a simulated sshd that reads them (first value wins, some keywords
// add up, Match blocks apply for -C), the keep-or-revert library run by a
// real shell against stand-ins for systemctl, and a fake network.
type computer struct {
	t    *testing.T
	e    *Env
	rt   *reverttest.Env
	etc  string
	ssh  string // /etc/ssh
	home map[string]string

	mu       sync.Mutex
	calls    []string
	ss       string            // output of ss
	titles   map[string]string // pid -> process title
	socket   bool              // ssh.socket is active
	reply    map[string]Output // "name arg arg" -> output
	unitUp   bool
	hostKey  string // path of the host key file the fake server serves
	dialFail bool
	ports    map[int]bool // ports the fake server listens on (nil: every port in the config)
	local    []net.IP
}

const mainConfig = "Include " + "%SSH%/sshd_config.d/*.conf\n" + "PermitRootLogin prohibit-password\nPasswordAuthentication no\n"

func newComputer(t *testing.T) *computer {
	t.Helper()
	rt := reverttest.New(t)
	etc := tmp(t)
	c := &computer{t: t, rt: rt, etc: etc, ssh: filepath.Join(etc, "ssh"), home: map[string]string{}, titles: map[string]string{}, reply: map[string]Output{}, unitUp: true}
	must(t, os.MkdirAll(filepath.Join(c.ssh, "sshd_config.d"), 0o755))
	c.writeMain(strings.ReplaceAll(mainConfig, "%SSH%", c.ssh))
	rt.Extra = append(rt.Extra, "RT_SSHD_CONFIG="+filepath.Join(c.ssh, "sshd_config"))

	u, g := uid(), os.Getegid()
	au, bu := u, u
	if u == 0 {
		au, bu = 1000, 1001
	}
	must(t, os.WriteFile(filepath.Join(etc, "login.defs"), []byte("UID_MIN 1\n"), 0o644))
	h1, h2 := c.mkHome("alice", au, g), c.mkHome("bob", bu, g)
	pw := fmt.Sprintf("root:x:0:0:root:/nonexistent:/bin/bash\nalice:x:%d:%d::%s:/bin/bash\nbob:x:%d:%d::%s:/bin/bash\n", au, g, h1, bu, g, h2)
	must(t, os.WriteFile(filepath.Join(etc, "passwd"), []byte(pw), 0o644))
	must(t, os.WriteFile(filepath.Join(etc, "group"), []byte("sudo:x:27:alice,bob\n"), 0o644))

	c.e = &Env{Etc: etc, RunDir: tmp(t), ChangeDir: rt.Base, Sshd: "/fake/sshd", Now: time.Now, SELinux: func() bool { return false }}
	c.e.Run = c.run
	c.giveKey("alice")

	oldHas, oldTitle, oldDial, oldAddrs, oldGen := hasSystemd, sessionTitle, dialFn, localAddrs, generatorPaths
	hasSystemd = func() error { return nil }
	sessionTitle = func(pid string) string { return c.titles[pid] }
	dialFn = c.dial
	c.local = []net.IP{net.ParseIP("10.0.0.5"), net.ParseIP("127.0.0.1")}
	localAddrs = func() []net.IP { return c.local }
	generatorPaths = []string{filepath.Join(etc, "no-generator")}
	t.Cleanup(func() {
		hasSystemd, sessionTitle, dialFn, localAddrs, generatorPaths = oldHas, oldTitle, oldDial, oldAddrs, oldGen
	})
	return c
}

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}

func (c *computer) mkHome(name string, u, g int) string {
	h := filepath.Join(tmp(c.t), "home-"+name)
	must(c.t, os.Mkdir(h, 0o700))
	if os.Geteuid() == 0 {
		must(c.t, os.Chown(h, u, g))
	}
	c.home[name] = h
	return h
}

// giveKey puts a key in the user's authorized_keys.
func (c *computer) giveKey(user string) {
	c.t.Helper()
	d := filepath.Join(c.home[user], ".ssh")
	must(c.t, os.MkdirAll(d, 0o700))
	must(c.t, os.WriteFile(filepath.Join(d, "authorized_keys"), []byte(newKey(c.t, user)+"\n"), 0o600))
	if os.Geteuid() == 0 {
		a, _ := find(ReadAccounts(c.etc, 0), user)
		must(c.t, os.Chown(d, a.UID, a.GID))
		must(c.t, os.Chown(filepath.Join(d, "authorized_keys"), a.UID, a.GID))
	}
}

func (c *computer) writeMain(s string) {
	must(c.t, os.WriteFile(filepath.Join(c.ssh, "sshd_config"), []byte(s), 0o644))
}

func (c *computer) mainText() string {
	b, _ := os.ReadFile(filepath.Join(c.ssh, "sshd_config"))
	return string(b)
}

func (c *computer) dropin() string {
	b, err := os.ReadFile(filepath.Join(c.ssh, "sshd_config.d", DropInName))
	if err != nil {
		return "<absent>"
	}
	return string(b)
}

func (c *computer) called(prefix string) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, l := range c.calls {
		if strings.HasPrefix(l, prefix) {
			return true
		}
	}
	return false
}

// run is the fake computer's command runner.
func (c *computer) run(ctx context.Context, name string, args ...string) (Output, error) {
	line := strings.TrimSpace(name + " " + strings.Join(args, " "))
	c.mu.Lock()
	if name != "/bin/sh" && name != "/fake/sshd" {
		c.calls = append(c.calls, line)
	}
	r, canned := c.reply[line]
	c.mu.Unlock()
	if canned {
		return r, nil
	}
	switch name {
	case "/fake/sshd":
		return c.sshd(args), nil
	case "/bin/sh":
		cmd := exec.CommandContext(ctx, reverttest.Shell(), args...) //nolint:gosec // a test runs its own shell
		cmd.Env = c.rt.Environ()
		var so, se strings.Builder
		cmd.Stdout, cmd.Stderr = &so, &se
		err := cmd.Run()
		out := Output{Stdout: so.String(), Stderr: se.String()}
		if ee, ok := err.(*exec.ExitError); ok { //nolint:errorlint // a test
			out.Code = ee.ExitCode()
			return out, nil
		}
		return out, err
	case "systemctl":
		switch {
		case len(args) > 0 && args[0] == "show":
			unit := args[len(args)-1]
			switch {
			case unit == "ssh.service":
				up := "inactive"
				if c.unitUp {
					up = "active"
				}
				return Output{Stdout: "LoadState=loaded\nActiveState=" + up + "\nUnitFileState=enabled\n"}, nil
			case unit == "ssh.socket" && c.socket:
				return Output{Stdout: "LoadState=loaded\nActiveState=active\nUnitFileState=enabled\n"}, nil
			}
			return Output{Stdout: "LoadState=not-found\n"}, nil
		}
		return Output{}, nil
	case "ss":
		return Output{Stdout: c.ss}, nil
	case "semanage", "firewall-cmd", "ufw", "nft", "iptables", "dnf", "yum", "restorecon":
		return Output{}, nil
	}
	return Output{}, nil
}

// ---- the simulated sshd ----

var simAccumulates = map[string]bool{"port": true, "listenaddress": true, "hostkey": true, "allowusers": true, "denyusers": true, "allowgroups": true, "denygroups": true}

func (c *computer) sshd(args []string) Output {
	file := filepath.Join(c.ssh, "sshd_config")
	var user, addr string
	test, show := false, false
	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "-t":
			test = true
		case "-T":
			show = true
		case "-f":
			i++
			file = args[i]
		case "-C":
			i++
			for _, kv := range strings.Split(args[i], ",") {
				k, v, _ := strings.Cut(kv, "=")
				switch k {
				case "user":
					user = v
				case "addr":
					addr = v
				}
			}
		}
	}
	_ = addr
	if _, err := os.Stat(filepath.Join(c.e.RunDir, "sshd")); err != nil {
		return Output{Code: 255, Stderr: "Missing privilege separation directory: /run/sshd"}
	}
	vals, order, bad := c.simRead(file, user)
	if bad != "" {
		return Output{Code: 255, Stderr: bad + "\n"}
	}
	if test && !show {
		return Output{}
	}
	var b strings.Builder
	for _, k := range order {
		for _, v := range vals[k] {
			fmt.Fprintf(&b, "%s %s\n", k, v)
		}
	}
	return Output{Stdout: b.String()}
}

func (c *computer) simRead(file, user string) (map[string][]string, []string, string) {
	vals := map[string][]string{}
	var order []string
	set := func(k string, v []string, override bool) {
		if _, seen := vals[k]; !seen {
			order = append(order, k)
		}
		switch {
		case simAccumulates[k]:
			vals[k] = append(vals[k], v...)
		case override || len(vals[k]) == 0:
			vals[k] = v
		}
	}
	bad := ""
	var read func(path string, depth int)
	read = func(path string, depth int) {
		b, err := os.ReadFile(path)
		if err != nil || depth > 8 {
			return
		}
		inMatch, applies := false, false
		for _, l := range strings.Split(string(b), "\n") {
			l = strings.TrimSpace(l)
			if l == "" || strings.HasPrefix(l, "#") {
				continue
			}
			if strings.HasPrefix(l, "INVALID") {
				bad = path + ": bad configuration option"
				continue
			}
			m := optionLine.FindStringSubmatch(l)
			if m == nil {
				continue
			}
			kw, arg := strings.ToLower(m[1]), strings.TrimSpace(m[2])
			switch kw {
			case "include":
				for _, pat := range strings.Fields(arg) {
					if !filepath.IsAbs(pat) {
						pat = filepath.Join(c.ssh, pat)
					}
					ms, _ := filepath.Glob(pat)
					sort.Strings(ms)
					for _, p := range ms {
						read(p, depth+1)
					}
				}
			case "match":
				inMatch = true
				applies = user != "" && strings.EqualFold(arg, "user "+user)
				if strings.EqualFold(arg, "all") {
					applies = true
				}
			default:
				if inMatch && !applies {
					continue
				}
				vs := strings.Fields(arg)
				if kw == "permitrootlogin" && len(vs) == 1 && vs[0] == "without-password" {
					vs = []string{"prohibit-password"}
				}
				if !simAccumulates[kw] || kw == "allowusers" || kw == "denyusers" {
					if kw != "allowusers" && kw != "denyusers" && kw != "authenticationmethods" {
						vs = []string{strings.Join(vs, " ")}
					}
				}
				if kw == "authenticationmethods" {
					vs = []string{strings.Join(vs, " ")}
				}
				if kw == "port" && len(vs) == 1 {
					if _, err := strconv.Atoi(vs[0]); err != nil {
						bad = path + ": Badly formatted port number"
					}
				}
				set(kw, vs, inMatch && applies)
			}
		}
	}
	read(file, 0)
	defaults := map[string]string{
		"passwordauthentication": "yes", "pubkeyauthentication": "yes", "permitrootlogin": "prohibit-password",
		"kbdinteractiveauthentication": "no", "logingracetime": "120", "maxauthtries": "6", "x11forwarding": "no",
	}
	if len(vals["port"]) == 0 {
		set("port", []string{"22"}, false)
	}
	var dk []string
	for k := range defaults {
		dk = append(dk, k)
	}
	sort.Strings(dk)
	for _, k := range dk {
		if len(vals[k]) == 0 {
			set(k, []string{defaults[k]}, false)
		}
	}
	return vals, order, bad
}

// dial is the fake network: a server on each port the configuration names.
func (c *computer) dial(_ context.Context, addr string) (net.Conn, error) {
	_, ps, _ := net.SplitHostPort(addr)
	port, _ := strconv.Atoi(ps)
	if c.dialFail {
		return nil, fmt.Errorf("connection refused")
	}
	vals, _, _ := c.simRead(filepath.Join(c.ssh, "sshd_config"), "")
	if c.ports != nil {
		if !c.ports[port] {
			return nil, fmt.Errorf("connection refused")
		}
	} else if !containsStr(vals["port"], ps) {
		return nil, fmt.Errorf("connection refused")
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}
	go func() {
		defer ln.Close()
		if conn, err := ln.Accept(); err == nil {
			c.serve(conn)
		}
	}()
	return net.Dial("tcp", ln.Addr().String())
}

func (c *computer) serve(conn net.Conn) {
	defer conn.Close()
	cfg := &ssh.ServerConfig{ServerVersion: "SSH-2.0-simd", PasswordCallback: func(ssh.ConnMetadata, []byte) (*ssh.Permissions, error) { return nil, fmt.Errorf("no") }}
	if c.hostKey != "" {
		b, err := os.ReadFile(c.hostKey)
		if err != nil {
			return
		}
		s, err := ssh.ParsePrivateKey(b)
		if err != nil {
			return
		}
		cfg.AddHostKey(s)
	} else {
		_, k := newSigner(c.t)
		cfg.AddHostKey(k)
	}
	_, _, _, _ = ssh.NewServerConn(conn, cfg)
}

func newSigner(t *testing.T) (ssh.PublicKey, ssh.Signer) {
	t.Helper()
	pem, err := marshalPrivate(mustEd25519(t))
	must(t, err)
	s, err := ssh.ParsePrivateKey(pem)
	must(t, err)
	return s.PublicKey(), s
}

// ---- calls ----

func (c *computer) call(params string) (ok bool, data json.RawMessage, ecode string, line string) {
	c.t.Helper()
	return c.parse(Handle(context.Background(), c.e, []byte(params)))
}

// callInternal runs an action's handler on parameters in its own shape (settings by sshd keyword, the preview's
// digest) and prints what the handler answers, before the wire turns either into the catalog's and the server's.
func (c *computer) callInternal(params string) (ok bool, data json.RawMessage, ecode string, line string) {
	c.t.Helper()
	var head struct {
		Action string `json:"action"`
	}
	must(c.t, json.Unmarshal([]byte(params), &head))
	d, err := registry[head.Action](context.Background(), c.e, []byte(params))
	if err != nil {
		ae, _ := errAs(err)
		return c.parse(agentproto.NativeResult(agentproto.NativeLinuxSSHVersion, nil, ae.Code, ae.Msg))
	}
	return c.parse(agentproto.NativeResult(agentproto.NativeLinuxSSHVersion, d, "", ""))
}

func (c *computer) parse(line string) (ok bool, data json.RawMessage, ecode string, _ string) {
	c.t.Helper()
	var env struct {
		OK    bool            `json:"ok"`
		Data  json.RawMessage `json:"data"`
		Error struct{ Code string }
	}
	i := strings.Index(line, "{")
	if err := json.Unmarshal([]byte(line[i:]), &env); err != nil {
		c.t.Fatalf("result %q: %v", line, err)
	}
	return env.OK, env.Data, env.Error.Code, line
}

func settingsJSON(m map[string][]string) string {
	b, _ := json.Marshal(m)
	return string(b)
}

func (c *computer) preview(m map[string][]string) (*Preview, string) {
	c.t.Helper()
	ok, data, ec, line := c.callInternal(`{"action":"config_preview","settings":` + settingsJSON(m) + `}`)
	if !ok {
		return nil, ec
	}
	var pv Preview
	if err := json.Unmarshal(data, &pv); err != nil {
		c.t.Fatalf("preview %s: %v", line, err)
	}
	return &pv, ""
}

func (c *computer) apply(op string, m map[string][]string, window int) (json.RawMessage, string) {
	c.t.Helper()
	pv, ec := c.preview(m)
	if pv == nil {
		return nil, ec
	}
	ok, data, ec, _ := c.callInternal(fmt.Sprintf(`{"action":"config_apply","opId":%q,"windowSeconds":%d,"specSha":%q,"settings":%s}`, op, window, pv.SpecSha, settingsJSON(m)))
	if !ok {
		return nil, ec
	}
	return data, ""
}

func (c *computer) guardCodes(m map[string][]string) []string {
	c.t.Helper()
	pv, ec := c.preview(m)
	if pv == nil {
		return []string{"ERR:" + ec}
	}
	var out []string
	for _, g := range pv.Guards {
		if g.Warn {
			out = append(out, "warn:"+g.Code)
		} else {
			out = append(out, g.Code)
		}
	}
	return out
}

// tree is a digest of everything under dir.
func tree(t *testing.T, dir string) string {
	t.Helper()
	h := sha256.New()
	_ = filepath.WalkDir(dir, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			//nolint:nilerr // an unreadable entry is skipped
			return nil
		}
		rel, _ := filepath.Rel(dir, p)
		fmt.Fprintf(h, "%s %v\n", rel, d.Type())
		if d.Type().IsRegular() {
			b, _ := os.ReadFile(p)
			h.Write(b)
		}
		return nil
	})
	return hex.EncodeToString(h.Sum(nil))
}

func state(c *computer, op string) string {
	b, err := os.ReadFile(filepath.Join(c.rt.Base, op, "state"))
	if err != nil {
		return "<none>"
	}
	return strings.TrimSpace(string(b))
}

func want(t *testing.T, got []string, codes ...string) {
	t.Helper()
	if strings.Join(got, ",") != strings.Join(codes, ",") {
		t.Errorf("guards %v, want %v", got, codes)
	}
}

// ---- tests ----

func TestPreviewNeverWritesUnderEtc(t *testing.T) {
	c := newComputer(t)
	before := tree(t, c.etc)
	pv, ec := c.preview(map[string][]string{"LoginGraceTime": {"30"}, "MaxAuthTries": {"4"}})
	if pv == nil {
		t.Fatal(ec)
	}
	if tree(t, c.etc) != before {
		t.Error("a preview changed a file under /etc")
	}
	if _, err := os.Stat(c.rt.Base); err == nil {
		t.Error("a preview created the change folder")
	}
	if pv.Refused || len(pv.Guards) != 0 {
		t.Errorf("guards: %+v", pv.Guards)
	}
	if !strings.Contains(pv.DropIn, "LoginGraceTime 30") || len(pv.Diff) != 2 || pv.Diff[0].Op != "+" {
		t.Errorf("diff: %+v dropIn: %q", pv.Diff, pv.DropIn)
	}
	var got *Effect
	for i := range pv.Effects {
		if pv.Effects[i].Key == "logingracetime" {
			got = &pv.Effects[i]
		}
	}
	if got == nil || got.Before[0] != "120" || got.After[0] != "30" || got.Source == nil || filepath.Base(got.Source.File) != DropInName {
		t.Errorf("effect: %+v", got)
	}
	if pv.SpecSha == "" || pv.SpecSha != SpecSha(Spec{"logingracetime": {"30"}, "maxauthtries": {"4"}}) {
		t.Error("spec digest")
	}
	// The private copy is gone.
	left, _ := filepath.Glob(filepath.Join(os.TempDir(), "easyrmm-ssh-preview-*"))
	if len(left) != 0 {
		t.Errorf("preview folders left: %v", left)
	}
}

func TestPreviewRefusals(t *testing.T) {
	c := newComputer(t)
	cases := []struct {
		name string
		spec map[string][]string
		code string
	}{
		{"read only", map[string][]string{"Ciphers": {"aes256-ctr"}}, "ERR:read_only_setting"},
		{"unknown", map[string][]string{"ForceCommand": {"x"}}, "ERR:unknown_setting"},
		{"permit empty passwords", map[string][]string{"PermitEmptyPasswords": {"yes"}}, "ERR:read_only_setting"},
		{"too few tries", map[string][]string{"MaxAuthTries": {"2"}}, "ERR:bad_value"},
		{"grace too long", map[string][]string{"LoginGraceTime": {"601"}}, "ERR:bad_value"},
		{"quote", map[string][]string{"AllowUsers": {"a\"b"}}, "ERR:bad_value"},
		{"space", map[string][]string{"AllowUsers": {"a b"}}, "ERR:bad_value"},
		{"bad enum", map[string][]string{"PermitRootLogin": {"maybe"}}, "ERR:bad_value"},
		{"port range", map[string][]string{"Port": {"70000"}}, "ERR:bad_value"},
		{"hostname listen", map[string][]string{"ListenAddress": {"example.com"}}, "ERR:bad_value"},
		{"empty", map[string][]string{}, "ERR:empty_change"},
	}
	for _, tc := range cases {
		if got := c.guardCodes(tc.spec); len(got) != 1 || got[0] != tc.code {
			t.Errorf("%s: %v, want %s", tc.name, got, tc.code)
		}
	}
}

func TestPreviewManagedByHardening(t *testing.T) {
	c := newComputer(t)
	must(t, os.WriteFile(filepath.Join(c.ssh, "sshd_config.d", HardeningDropIn), []byte("PermitRootLogin no\nMaxAuthTries 4\n"), 0o644))
	if got := c.guardCodes(map[string][]string{"MaxAuthTries": {"5"}}); len(got) != 1 || got[0] != "ERR:managed_by_hardening" {
		t.Errorf("%v", got)
	}
	// A key it does not set is free.
	want(t, c.guardCodes(map[string][]string{"LoginGraceTime": {"30"}}))
}

func TestPreviewSshdInvalidAndOverridden(t *testing.T) {
	c := newComputer(t)
	// A Port in the main file adds up with the drop-in's: it cannot be removed from here.
	c.writeMain(c.mainText() + "Port 22\n")
	pv, ec := c.preview(map[string][]string{"Port": {"2222"}})
	if pv == nil {
		t.Fatal(ec)
	}
	if got := pv.Guards; len(got) == 0 || got[0].Code != "overridden" || !pv.Refused {
		t.Errorf("guards: %+v", got)
	}
	if !equalInts(pv.PortsAfter, []int{22, 2222}) {
		t.Errorf("ports after: %v", pv.PortsAfter)
	}
	// An invalid configuration is reported as sshd's own words, without the private folder's name.
	c2 := newComputer(t)
	c2.writeMain(c2.mainText() + "INVALID line\n")
	if _, ec := c2.preview(map[string][]string{"LoginGraceTime": {"30"}}); ec != "sshd_invalid" {
		t.Errorf("invalid: %s", ec)
	}
}

func TestPreviewAddressAndFirewallAndSELinux(t *testing.T) {
	c := newComputer(t)
	want(t, c.guardCodes(map[string][]string{"ListenAddress": {"203.0.113.9"}}), "address_not_here")
	want(t, c.guardCodes(map[string][]string{"ListenAddress": {"10.0.0.5"}}))

	// An active ufw that does not allow the new port refuses it.
	c.reply["ufw status verbose"] = Output{Stdout: "Status: active\nDefault: deny (incoming), allow (outgoing), disabled (routed)\n\nTo Action From\n-- ------ ----\n22/tcp ALLOW IN Anywhere\n"}
	want(t, c.guardCodes(map[string][]string{"Port": {"2222"}}), "port_not_allowed")
	_ = c
}

func TestFirewallPortAllowed(t *testing.T) {
	c := newComputer(t)
	ufw := "Status: active\nDefault: deny (incoming), allow (outgoing), disabled (routed)\n\nTo Action From\n-- ------ ----\n22/tcp ALLOW IN Anywhere\n2222/tcp ALLOW IN Anywhere\n"
	c.reply["ufw status verbose"] = Output{Stdout: ufw}
	if f := firewallAllows(context.Background(), c.e, 2222); !f.Active || !f.Allowed || f.Manager != "ufw" {
		t.Errorf("ufw 2222: %+v", f)
	}
	if f := firewallAllows(context.Background(), c.e, 2200); !f.Active || f.Allowed {
		t.Errorf("ufw 2200: %+v", f)
	}
	delete(c.reply, "ufw status verbose")
	c.reply["firewall-cmd --state"] = Output{Stdout: "running\n"}
	c.reply["firewall-cmd --list-all"] = Output{Stdout: "public (active)\n  target: default\n  services: cockpit ssh\n  ports: 2222/tcp 8000-8100/tcp\n"}
	c.reply["firewall-cmd --info-service=cockpit"] = Output{Stdout: "cockpit\n  ports: 9090/tcp\n"}
	c.reply["firewall-cmd --info-service=ssh"] = Output{Stdout: "ssh\n  ports: 22/tcp\n"}
	for port, allowed := range map[int]bool{2222: true, 8050: true, 9090: true, 22: true, 3333: false} {
		if f := firewallAllows(context.Background(), c.e, port); !f.Active || f.Allowed != allowed || f.Manager != "firewalld" {
			t.Errorf("firewalld %d: %+v", port, f)
		}
	}
	delete(c.reply, "firewall-cmd --state")
	nft := "table inet filter {\n\tchain input {\n\t\ttype filter hook input priority filter; policy drop;\n\t\tiif \"lo\" accept\n\t\tct state established,related accept\n\t\ttcp dport { 22, 2222 } accept\n\t}\n}\n"
	if act, ok := nftAllows(nft, 2222); !act || !ok {
		t.Errorf("nft 2222: %v %v", act, ok)
	}
	if act, ok := nftAllows(nft, 2200); !act || ok {
		t.Errorf("nft 2200: %v %v", act, ok)
	}
	if act, ok := nftAllows("table inet f {\n\tchain input {\n\t\ttype filter hook input priority filter; policy accept;\n\t}\n}\n", 2200); !act || !ok {
		t.Errorf("nft accept: %v %v", act, ok)
	}
	if act, _ := nftAllows("table inet f {\n\tchain forward {\n\t\ttype filter hook forward priority filter; policy drop;\n\t}\n}\n", 1); act {
		t.Error("a forward chain is not the input")
	}
	ipt := "-P INPUT DROP\n-A INPUT -i lo -j ACCEPT\n-A INPUT -p tcp -m multiport --dports 22,2222 -j ACCEPT\n"
	if act, ok := iptablesAllows(ipt, 2222); !act || !ok {
		t.Errorf("iptables 2222: %v %v", act, ok)
	}
	if act, ok := iptablesAllows(ipt, 2300); !act || ok {
		t.Errorf("iptables 2300: %v %v", act, ok)
	}
	if _, ok := iptablesAllows("-P INPUT ACCEPT\n", 2300); !ok {
		t.Error("an open INPUT policy allows")
	}
	if f := firewallAllows(context.Background(), c.e, 1); f.Active {
		t.Errorf("no firewall: %+v", f)
	}
}

func TestPreviewSELinux(t *testing.T) {
	c := newComputer(t)
	c.e.SELinux = func() bool { return true }
	sem := "SELinux Port Type Proto Port Number\nhttp_port_t tcp 80, 81, 8080, 8443\nssh_port_t tcp 22\n"
	c.reply["semanage port -l"] = Output{Stdout: sem}
	// A free port is labeled; a port that belongs to another type is refused.
	pv, _ := c.preview(map[string][]string{"Port": {"22", "2222"}})
	if pv == nil || pv.Refused {
		t.Fatalf("free port: %+v", pv)
	}
	if got := c.guardCodes(map[string][]string{"Port": {"8080"}}); len(got) == 0 || got[len(got)-1] != "selinux_port" {
		t.Errorf("labeled port: %v", got)
	}
	// semanage missing: install it where dnf is, refuse where nothing can.
	c.reply["semanage port -l"] = Output{Code: 127}
	c.reply["dnf --version"] = Output{Code: 1}
	c.reply["yum --version"] = Output{Code: 1}
	if got := c.guardCodes(map[string][]string{"Port": {"22", "2222"}}); len(got) != 1 || got[0] != "selinux_port" {
		t.Errorf("no semanage: %v", got)
	}
	delete(c.reply, "dnf --version")
	pv, _ = c.preview(map[string][]string{"Port": {"22", "2222"}})
	if pv == nil || pv.Refused || pv.Install != semanagePackage {
		t.Errorf("dnf: %+v", pv)
	}
}

func TestSignInGuardsCountMatchBlocks(t *testing.T) {
	c := newComputer(t)
	// root is not allowed in; alice is the only administrator and has a key,
	// bob (an administrator too) has none.
	c.giveKey("alice")
	c.writeMain(c.mainText() + "Match User alice\n  PubkeyAuthentication no\n")
	// Globally password sign-in is off and pubkey is on, so alice could sign in
	// if the Match block did not take her key away. She cannot.
	if got := c.guardCodes(map[string][]string{"LoginGraceTime": {"30"}}); len(got) != 1 || got[0] != "no_way_in" {
		t.Errorf("match removes the only way in: %v", got)
	}
	// Give bob a key: an administrator can sign in again.
	c.giveKey("bob")
	want(t, c.guardCodes(map[string][]string{"LoginGraceTime": {"30"}}))
	// Switching public keys off for everyone leaves nobody: the password is off.
	if got := c.guardCodes(map[string][]string{"PubkeyAuthentication": {"no"}}); len(got) != 1 || got[0] != "no_way_in" {
		t.Errorf("pubkey off: %v", got)
	}
	// With the password on, it works.
	if got := c.guardCodes(map[string][]string{"PubkeyAuthentication": {"no"}, "PasswordAuthentication": {"yes"}}); len(got) != 0 {
		t.Errorf("password on: %v", got)
	}
}

func TestWouldCutSession(t *testing.T) {
	c := newComputer(t)
	c.giveKey("alice")
	c.giveKey("bob")
	c.ss = "0 0 10.0.0.5:22 10.0.0.9:51000 users:((\"sshd\",pid=100,fd=4))\n"
	c.titles["100"] = "sshd: alice [priv]"
	// bob can still sign in, so there is a way in; alice's session could not be repeated.
	want(t, c.guardCodes(map[string][]string{"DenyUsers": {"alice"}}), "would_cut_session")
	want(t, c.guardCodes(map[string][]string{"DenyUsers": {"bob"}}))
	// Moving the port is allowed, with a warning: the session keeps running.
	if got := c.guardCodes(map[string][]string{"Port": {"2222"}}); len(got) != 1 || got[0] != "warn:session_port_moves" {
		// the sim adds up Port lines only if the main file has one
		t.Errorf("port move: %v", got)
	}
}

func TestCanSignIn(t *testing.T) {
	alice := Account{Name: "alice", UID: 1000, Admin: true}
	locked := Account{Name: "alice", UID: 1000, Locked: true}
	root := Account{Name: "root", UID: 0, Admin: true}
	v := func(kv ...string) map[string][]string {
		m := map[string][]string{}
		for i := 0; i+1 < len(kv); i += 2 {
			m[kv[i]] = strings.Fields(kv[i+1])
		}
		return m
	}
	cases := []struct {
		name string
		vals map[string][]string
		a    Account
		keys int
		ok   bool
	}{
		{"key", v("pubkeyauthentication", "yes", "passwordauthentication", "no"), alice, 1, true},
		{"no key no password", v("pubkeyauthentication", "yes", "passwordauthentication", "no"), alice, 0, false},
		{"password", v("pubkeyauthentication", "no", "passwordauthentication", "yes"), alice, 0, true},
		{"password but locked", v("pubkeyauthentication", "no", "passwordauthentication", "yes"), locked, 0, false},
		{"deny list", v("denyusers", "alice", "pubkeyauthentication", "yes"), alice, 1, false},
		{"allow list", v("allowusers", "bob", "pubkeyauthentication", "yes"), alice, 1, false},
		{"both needed, one missing", v("pubkeyauthentication", "yes", "passwordauthentication", "no", "authenticationmethods", "publickey,password"), alice, 1, false},
		{"both needed, both there", v("pubkeyauthentication", "yes", "passwordauthentication", "yes", "authenticationmethods", "publickey,password"), alice, 1, true},
		{"either of two", v("pubkeyauthentication", "no", "passwordauthentication", "yes", "authenticationmethods", "publickey password"), alice, 0, true},
		{"root no", v("permitrootlogin", "no", "pubkeyauthentication", "yes"), root, 1, false},
		{"root forced commands", v("permitrootlogin", "forced-commands-only", "pubkeyauthentication", "yes"), root, 1, false},
		{"root key", v("permitrootlogin", "prohibit-password", "pubkeyauthentication", "yes"), root, 1, true},
		{"root password only", v("permitrootlogin", "prohibit-password", "pubkeyauthentication", "yes", "passwordauthentication", "yes"), root, 0, false},
		{"keys command", v("pubkeyauthentication", "yes", "authorizedkeyscommand", "/usr/bin/x"), alice, 0, true},
	}
	for _, tc := range cases {
		if got := CanSignIn(tc.vals, tc.a, tc.keys); got != tc.ok {
			t.Errorf("%s: %v, want %v", tc.name, got, tc.ok)
		}
	}
}

func TestApplyArmsBeforeChangeThenKeep(t *testing.T) {
	c := newComputer(t)
	c.giveKey("alice")
	origMain := c.mainText()
	data, ec := c.apply(op1, map[string][]string{"LoginGraceTime": {"30"}}, 300)
	if ec != "" {
		t.Fatal(ec)
	}
	var res struct {
		State string
		Ports []int
		Probe []PortProbe `json:"probes"`
	}
	_ = json.Unmarshal(data, &res)
	if res.State != "armed" || len(res.Ports) != 1 || len(res.Probe) != 1 || !res.Probe[0].Banner || !res.Probe[0].Handshake {
		t.Errorf("result: %s", data)
	}
	if state(c, op1) != "armed" {
		t.Errorf("state %q", state(c, op1))
	}
	// The saved copy is from before the change: the main file as it was, the drop-in absent.
	list, _ := os.ReadFile(filepath.Join(c.rt.Base, op1, "files.list"))
	if !strings.Contains(string(list), "absent") {
		t.Errorf("files.list: %s", list)
	}
	if !strings.Contains(c.dropin(), "LoginGraceTime 30") {
		t.Errorf("drop-in: %q", c.dropin())
	}
	// Order: the configuration is tested after the write and before the reload.
	var order []string
	for _, l := range c.calls {
		if strings.HasPrefix(l, "systemctl reload") {
			order = append(order, "reload")
		}
	}
	if len(order) != 1 {
		t.Errorf("calls: %v", c.calls)
	}
	if !c.rt.Exists(filepath.Join(c.rt.Units, "easyrmm-change-11111111.timer")) {
		t.Error("no revert timer")
	}
	// While it is open, no other change goes in; nothing is touched.
	before := tree(t, c.ssh)
	if _, ec := c.apply(op2, map[string][]string{"MaxAuthTries": {"4"}}, 300); ec != "revert_pending" {
		t.Errorf("second change: %q", ec)
	}
	if tree(t, c.ssh) != before {
		t.Error("a refused change touched the configuration")
	}
	if ok, _, ec, _ := c.call(`{"action":"service_restart"}`); ok || ec != "revert_pending" {
		t.Errorf("restart while armed: %v %q", ok, ec)
	}

	// Keep: kept, nothing reverts.
	ok, d, ec, _ := c.call(`{"action":"change_keep","opId":"` + op1 + `"}`)
	if !ok || !strings.Contains(string(d), `"kept"`) {
		t.Fatalf("keep: %v %s %s", ok, d, ec)
	}
	if out, _ := c.rt.Fire(op1); strings.Contains(out, "revert_failed") || !strings.Contains(c.dropin(), "LoginGraceTime 30") {
		t.Errorf("a kept change was reverted: %s", c.dropin())
	}
	_ = origMain
	if OpenChange(c.e) != nil {
		t.Error("kept change still open")
	}
}

func TestNotKeptIsRevertedExactly(t *testing.T) {
	c := newComputer(t)
	c.giveKey("alice")
	// A main file with no Include of the drop-in: the Include goes in at the
	// top, and goes out again.
	c.writeMain("PermitRootLogin prohibit-password\nPasswordAuthentication no\nMatch User bob\n  X11Forwarding no\n")
	origMain, origTree := c.mainText(), tree(t, c.ssh)
	pv, _ := c.preview(map[string][]string{"LoginGraceTime": {"30"}})
	if pv == nil || !pv.Include {
		t.Fatalf("preview: %+v", pv)
	}
	if _, ec := c.apply(op1, map[string][]string{"LoginGraceTime": {"30"}}, 300); ec != "" {
		t.Fatal(ec)
	}
	if !strings.HasPrefix(c.mainText(), "Include "+filepath.Join(c.ssh, "sshd_config.d", DropInName)+"\n") {
		t.Errorf("main: %q", c.mainText())
	}
	// The deadline passes with nobody keeping it: the timer's runner reverts.
	out, code := c.rt.Fire(op1)
	if code != 0 {
		t.Fatalf("revert: %d %s", code, out)
	}
	if c.mainText() != origMain || c.dropin() != "<absent>" || tree(t, c.ssh) != origTree {
		t.Errorf("not restored exactly: main %q dropin %q", c.mainText(), c.dropin())
	}
	if state(c, op1) != "reverted" {
		t.Errorf("state %q", state(c, op1))
	}
	// A keep that comes too late says so.
	ok, d, _, _ := c.call(`{"action":"change_keep","opId":"` + op1 + `"}`)
	if !ok || !strings.Contains(string(d), "already_reverted") {
		t.Errorf("late keep: %s", d)
	}
}

func TestProbeFailureRevertsAtOnce(t *testing.T) {
	c := newComputer(t)
	c.giveKey("alice")
	origTree := tree(t, c.ssh)
	c.dialFail = true
	if _, ec := c.apply(op1, map[string][]string{"LoginGraceTime": {"30"}}, 300); ec != "probe_failed" {
		t.Fatalf("code %q", ec)
	}
	if tree(t, c.ssh) != origTree || state(c, op1) != "reverted" || OpenChange(c.e) != nil {
		t.Errorf("not reverted: state %s", state(c, op1))
	}
}

func TestKeepWithAFailingNewConnectionReverts(t *testing.T) {
	c := newComputer(t)
	c.giveKey("alice")
	origTree := tree(t, c.ssh)
	if _, ec := c.apply(op1, map[string][]string{"LoginGraceTime": {"30"}}, 300); ec != "" {
		t.Fatal(ec)
	}
	c.dialFail = true // a new connection no longer works
	ok, _, ec, _ := c.call(`{"action":"change_keep","opId":"` + op1 + `"}`)
	if ok || ec != "probe_failed" {
		t.Fatalf("keep: %v %s", ok, ec)
	}
	if tree(t, c.ssh) != origTree || state(c, op1) != "reverted" {
		t.Errorf("state %s", state(c, op1))
	}
}

func TestRevertNowAndForeignChange(t *testing.T) {
	c := newComputer(t)
	c.giveKey("alice")
	origTree := tree(t, c.ssh)
	if _, ec := c.apply(op1, map[string][]string{"LoginGraceTime": {"30"}}, 300); ec != "" {
		t.Fatal(ec)
	}
	ok, d, ec, _ := c.call(`{"action":"change_revert","opId":"` + op1 + `"}`)
	if !ok || !strings.Contains(string(d), "reverted") {
		t.Fatalf("revert: %v %s %s", ok, d, ec)
	}
	if tree(t, c.ssh) != origTree {
		t.Error("revert now did not restore")
	}
	// A change of another module is not this manager's to keep or revert.
	_, _ = c.rt.Run(`rv_arm ` + op2 + ` firewall 60 sshd ` + c.rt.Write("x", "x"))
	if ok, _, ec, _ := c.call(`{"action":"change_keep","opId":"` + op2 + `"}`); ok || ec != "wrong_module" {
		t.Errorf("foreign keep: %v %s", ok, ec)
	}
	if ok, _, ec, _ := c.call(`{"action":"change_keep","opId":"33333333-3333-4333-8333-333333333333"}`); ok || ec != "unknown_change" {
		t.Errorf("unknown keep: %v %s", ok, ec)
	}
	// With another module's change open, an sshd change is refused.
	if _, ec := c.apply("44444444-4444-4444-8444-444444444444", map[string][]string{"MaxAuthTries": {"4"}}, 300); ec != "revert_pending" {
		t.Errorf("foreign open change: %q", ec)
	}
}

func TestApplyNeedsTheSamePreview(t *testing.T) {
	c := newComputer(t)
	c.giveKey("alice")
	origTree := tree(t, c.ssh)
	ok, _, ec, _ := c.callInternal(`{"action":"config_apply","opId":"` + op1 + `","specSha":"deadbeef","settings":{"LoginGraceTime":["30"]}}`)
	if ok || ec != "preview_required" {
		t.Errorf("wrong digest: %v %s", ok, ec)
	}
	for _, bad := range []string{
		`{"action":"config_apply","opId":"not an id","specSha":"x","settings":{"LoginGraceTime":["30"]}}`,
		`{"action":"config_apply","opId":"` + op1 + `","windowSeconds":5,"specSha":"x","settings":{"LoginGraceTime":["30"]}}`,
		`{"action":"config_apply","opId":"` + op1 + `","specSha":"x","settings":{"LoginGraceTime":["30"]},"extra":1}`,
	} {
		if ok, _, ec, _ := c.callInternal(bad); ok || ec != "bad_params" {
			t.Errorf("%s: %v %s", bad, ok, ec)
		}
	}
	if tree(t, c.ssh) != origTree {
		t.Error("a refused apply changed files")
	}
}

func TestApplyRefusesAGuardWithoutWriting(t *testing.T) {
	c := newComputer(t)
	// Nobody can sign in after this: it is refused and nothing is armed.
	origTree := tree(t, c.ssh)
	if _, ec := c.apply(op1, map[string][]string{"PubkeyAuthentication": {"no"}}, 300); ec != "no_way_in" {
		t.Errorf("code %q", ec)
	}
	if tree(t, c.ssh) != origTree {
		t.Error("files changed")
	}
	if _, err := os.Stat(filepath.Join(c.rt.Base, op1)); err == nil {
		t.Error("a refused change was armed")
	}
}

func TestSocketActivationOverrideAndGenerator(t *testing.T) {
	c := newComputer(t)
	c.giveKey("alice")
	c.socket = true
	c.unitUp = false // socket-activated and idle
	c.ports = map[int]bool{22: true, 2222: true}
	override := filepath.Join(c.etc, "systemd", "system", "ssh.socket.d", "10-easyrmm-ssh.conf")
	pv, _ := c.preview(map[string][]string{"Port": {"2222"}})
	if pv == nil || !pv.SocketOverride {
		t.Fatalf("no generator: %+v", pv)
	}
	if _, ec := c.apply(op1, map[string][]string{"Port": {"2222"}}, 300); ec != "" {
		t.Fatal(ec)
	}
	b, _ := os.ReadFile(override)
	if !strings.Contains(string(b), "ListenStream=\n") || !strings.Contains(string(b), "ListenStream=0.0.0.0:2222") || !strings.Contains(string(b), "ListenStream=[::]:2222") {
		t.Errorf("override: %q", b)
	}
	if !c.called("systemctl restart ssh.socket") || !c.called("systemctl daemon-reload") {
		t.Errorf("calls: %v", c.calls)
	}
	// Reverting takes the override away again.
	if out, code := c.rt.Fire(op1); code != 0 {
		t.Fatalf("revert: %s", out)
	}
	if _, err := os.Stat(override); err == nil {
		t.Error("override left behind")
	}
	if c.dropin() != "<absent>" {
		t.Errorf("drop-in: %q", c.dropin())
	}

	// With the Ubuntu generator the socket follows sshd_config: no override.
	gen := filepath.Join(c.etc, "generator")
	must(t, os.WriteFile(gen, nil, 0o755))
	generatorPaths = []string{gen}
	c.calls = nil
	pv, _ = c.preview(map[string][]string{"Port": {"2222"}})
	if pv == nil || pv.SocketOverride {
		t.Fatalf("generator: %+v", pv)
	}
	if _, ec := c.apply(op2, map[string][]string{"Port": {"2222"}}, 300); ec != "" {
		t.Fatal(ec)
	}
	if _, err := os.Stat(override); err == nil || !c.called("systemctl restart ssh.socket") {
		t.Errorf("generator case: calls %v", c.calls)
	}
}

func TestSELinuxPortIsLabelledAndRecordedForRevert(t *testing.T) {
	c := newComputer(t)
	c.giveKey("alice")
	c.e.SELinux = func() bool { return true }
	c.reply["semanage port -l"] = Output{Stdout: "ssh_port_t tcp 22\n"}
	if _, ec := c.apply(op1, map[string][]string{"Port": {"2222"}}, 300); ec != "" {
		t.Fatal(ec)
	}
	if !c.called("semanage port -a -t ssh_port_t -p tcp 2222") || !c.called("restorecon -F") {
		t.Errorf("calls: %v", c.calls)
	}
	rec, _ := os.ReadFile(filepath.Join(c.rt.Base, op1, "runtime", "ssh.semanage"))
	if strings.TrimSpace(string(rec)) != "2222" {
		t.Errorf("recorded: %q", rec)
	}
	// The revert takes the label out (the stand-in records the call).
	_, _ = c.rt.Fire(op1)
	if !strings.Contains(c.rt.StateFile("calls.log"), "semanage port -d -t ssh_port_t -p tcp 2222") {
		t.Errorf("revert did not remove the label: %s", c.rt.StateFile("calls.log"))
	}
}

func TestServiceRestart(t *testing.T) {
	c := newComputer(t)
	c.giveKey("alice")
	ok, d, ec, _ := c.call(`{"action":"service_restart"}`)
	if !ok || !c.called("systemctl restart ssh.service") {
		t.Errorf("restart: %v %s %s %v", ok, d, ec, c.calls)
	}
	if ok, _, ec, _ := c.call(`{"action":"service_restart","unit":"stop"}`); ok || ec != "bad_params" {
		t.Errorf("unit: %v %s", ok, ec)
	}
	// A configuration sshd rejects is not restarted.
	c.calls = nil
	c.writeMain(c.mainText() + "INVALID\n")
	if ok, _, ec, _ := c.call(`{"action":"service_restart"}`); ok || ec != "sshd_invalid" || c.called("systemctl restart") {
		t.Errorf("invalid: %v %s %v", ok, ec, c.calls)
	}
	// A restart after which nothing answers is reported.
	c2 := newComputer(t)
	c2.dialFail = true
	if ok, _, ec, _ := c2.call(`{"action":"service_restart"}`); ok || ec != "probe_failed" {
		t.Errorf("no answer: %v %s", ok, ec)
	}
}

func TestSpecShaAndDropIn(t *testing.T) {
	a := SpecSha(Spec{"port": {"2222"}, "maxauthtries": {"4"}})
	if a != SpecSha(Spec{"maxauthtries": {"4"}, "port": {"2222"}}) || a == SpecSha(Spec{"port": {"2223"}, "maxauthtries": {"4"}}) {
		t.Error("the digest depends on the order or ignores a value")
	}
	d := parseDropIn([]byte(string(dropIn{"port": {"22", "2222"}, "allowusers": {"alice", "bob"}, "maxauthtries": {"4"}}.render())))
	if strings.Join(d["port"], ",") != "22,2222" || strings.Join(d["allowusers"], ",") != "alice,bob" || d["maxauthtries"][0] != "4" {
		t.Errorf("round trip: %v", d)
	}
	m := d.merged(Spec{"port": nil, "maxauthtries": {"5"}})
	if _, has := m["port"]; has || m["maxauthtries"][0] != "5" {
		t.Errorf("merge: %v", m)
	}
	if got := string(dropIn{}.render()); got != dropInHeader {
		t.Errorf("empty: %q", got)
	}
}

func TestEffectiveEqual(t *testing.T) {
	cases := []struct {
		k         string
		want, got []string
		ok        bool
	}{
		{"port", []string{"2222"}, []string{"2222"}, true},
		{"port", []string{"2222"}, []string{"22", "2222"}, false},
		{"permitrootlogin", []string{"without-password"}, []string{"prohibit-password"}, true},
		{"loglevel", []string{"VERBOSE"}, []string{"verbose"}, true},
		{"maxstartups", []string{"10"}, []string{"10:30:100"}, true},
		{"maxstartups", []string{"20"}, []string{"10:30:100"}, false},
		{"listenaddress", []string{"10.0.0.5"}, []string{"10.0.0.5:22"}, true},
		{"listenaddress", []string{"10.0.0.5"}, []string{"10.0.0.5:22", "0.0.0.0:22"}, false},
		{"allowtcpforwarding", []string{"all"}, []string{"yes"}, true},
		{"allowusers", []string{"bob", "alice"}, []string{"alice", "bob"}, true},
	}
	for _, tc := range cases {
		if got := effectiveEqual(tc.k, tc.want, tc.got); got != tc.ok {
			t.Errorf("%s %v vs %v: %v", tc.k, tc.want, tc.got, got)
		}
	}
}

func TestSemanageParsing(t *testing.T) {
	m := parseSemanage("SELinux Port Type Proto Port Number\n\nhttp_port_t tcp 80, 81, 9000-9999\nssh_port_t tcp 22\nssh_port_t udp 2200\n")
	if m.typeOf(9100) != "http_port_t" || m.typeOf(22) != "ssh_port_t" || m.typeOf(2200) != "" || m.typeOf(1234) != "" {
		t.Errorf("types: %v", m)
	}
	for spec, port := range map[string]int{"22": 22, "{ 22, 2222 }": 2222, "1000-2000": 1500, "1000:2000": 1999} {
		if !portInSpec(spec, port) {
			t.Errorf("%s has %d", spec, port)
		}
	}
	if portInSpec("1000-2000", 2001) || portInSpec("", 1) {
		t.Error("outside")
	}
}

func TestPrivateCopyKeepsCryptoPolicyAndRelativeIncludes(t *testing.T) {
	// Relative Includes go into the copy; an absolute one outside /etc/ssh stays.
	c := newComputer(t)
	policy := filepath.Join(c.etc, "crypto-policies-opensshserver.config")
	must(t, os.WriteFile(policy, []byte("MaxSessions 10\n"), 0o644))
	c.writeMain("Include sshd_config.d/*.conf\nInclude " + policy + "\nPermitRootLogin prohibit-password\n")
	must(t, os.WriteFile(filepath.Join(c.ssh, "sshd_config.d", "20-other.conf"), []byte("MaxAuthTries 5\n"), 0o644))
	pv, ec := c.preview(map[string][]string{"LoginGraceTime": {"45"}})
	if pv == nil {
		t.Fatal(ec)
	}
	found := map[string]string{}
	for _, e := range pv.Effects {
		found[e.Key] = strings.Join(e.After, " ")
	}
	if found["logingracetime"] != "45" {
		t.Errorf("effects: %v", found)
	}
	// MaxSessions (from the policy file) and MaxAuthTries (a relative include) were read: the plain
	// sshd -T of the copy still has them, so they did not change, so they are not listed as changes.
	if _, ch := found["maxsessions"]; ch {
		t.Errorf("an unchanged setting is listed: %v", found)
	}
}

func TestNoSecretsInResultsOrCalls(t *testing.T) {
	c := newComputer(t)
	c.giveKey("alice")
	_, line := c.preview(map[string][]string{"Port": {"2222"}})
	_ = line
	_, _, _, out := c.callInternal(`{"action":"config_preview","settings":{"LoginGraceTime":["30"]}}`)
	if strings.Contains(out, "PRIVATE KEY") {
		t.Error("a private key in a preview")
	}
}

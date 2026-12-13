//go:build linux

package sshmgr

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"syscall"

	"github.com/paulmataruso/easyrmm/internal/linuxrevert"
)

// sshd settings: preview and apply (ADR-0102).
//
// The preview works on a private copy of the configuration tree and writes
// nothing under /etc. Apply arms keep-or-revert (internal/linuxrevert) first,
// then writes EasyRMM's drop-in, tests it with sshd -t, reloads sshd and
// connects to every port. Anything that fails after the arming reverts at
// once. Nobody keeps a change but a person, who has first opened a new
// connection.

func init() {
	Register("config_preview", configPreview)
	Register("config_apply", configApply)
	Register("change_keep", changeKeep)
	Register("change_revert", changeRevert)
	Register("service_restart", serviceRestart)
}

const (
	// DropInName is EasyRMM's own drop-in. It sorts after the hardening
	// drop-in (00-), whose keys are read-only here.
	DropInName = "10-easyrmm-ssh.conf"
	// ChangeModule is the module name of the changes this package arms.
	ChangeModule = "linux_ssh"

	defaultWindow = 600
	minWindow     = 300
	maxWindow     = 1800
)

// setting describes one sshd keyword the console may set.
type setting struct {
	name  string // the keyword as sshd writes it
	check func(vals []string) string
	// multiLine: one line per value in the file (the keyword accumulates).
	multiLine bool
}

var (
	yesNo       = enum("yes", "no")
	identRe     = regexp.MustCompile(`^[A-Za-z0-9_.*?!@:\-]{1,128}$`)
	userHostRe  = regexp.MustCompile(`^[A-Za-z0-9_.*?!\-]{1,64}@[A-Za-z0-9_.*?:/!\-]{1,80}$`)
	methodNames = map[string]bool{"publickey": true, "password": true, "keyboard-interactive": true, "hostbased": true, "gssapi-with-mic": true}
	maxStartups = regexp.MustCompile(`^[0-9]{1,4}(:[0-9]{1,3}:[0-9]{1,4})?$`)
)

func enum(allowed ...string) func([]string) string {
	return func(v []string) string {
		if len(v) != 1 {
			return "Give one value."
		}
		for _, a := range allowed {
			if strings.EqualFold(v[0], a) {
				return ""
			}
		}
		return "Choose one of: " + strings.Join(allowed, ", ") + "."
	}
}

func intRange(lo, hi int) func([]string) string {
	return func(v []string) string {
		if len(v) != 1 {
			return "Give one number."
		}
		n, err := strconv.Atoi(v[0])
		if err != nil || n < lo || n > hi {
			return fmt.Sprintf("Give a whole number from %d to %d.", lo, hi)
		}
		return ""
	}
}

func nameList(max int) func([]string) string {
	return func(v []string) string {
		if len(v) == 0 || len(v) > max {
			return fmt.Sprintf("Give 1 to %d names.", max)
		}
		for _, x := range v {
			if !identRe.MatchString(x) && !userHostRe.MatchString(x) {
				return "A name has a character that is not allowed."
			}
		}
		return ""
	}
}

func portList(v []string) string {
	if len(v) == 0 || len(v) > 8 {
		return "Give 1 to 8 ports."
	}
	seen := map[int]bool{}
	for _, x := range v {
		n, err := strconv.Atoi(x)
		if err != nil || n < 1 || n > 65535 || strconv.Itoa(n) != x {
			return "A port is a whole number from 1 to 65535."
		}
		if seen[n] {
			return "A port is given twice."
		}
		seen[n] = true
	}
	return ""
}

func authMethods(v []string) string {
	if len(v) == 0 || len(v) > 8 {
		return "Give 1 to 8 methods."
	}
	for _, alt := range v {
		if alt == "any" && len(v) == 1 {
			continue
		}
		for _, m := range strings.Split(alt, ",") {
			m = strings.TrimSuffix(m, ":bsdauth")
			if !methodNames[m] {
				return "Methods are publickey, password, keyboard-interactive, hostbased and gssapi-with-mic."
			}
		}
	}
	return ""
}

func listenAddrs(v []string) string {
	if len(v) == 0 || len(v) > 8 {
		return "Give 1 to 8 addresses."
	}
	for _, x := range v {
		if _, err := parseListen(x); err != "" {
			return err
		}
	}
	return ""
}

func startups(v []string) string {
	if len(v) != 1 || !maxStartups.MatchString(v[0]) {
		return "Give a number, or start:rate:full such as 10:30:100."
	}
	return ""
}

// settings is the catalog of what the console may change.
var settings = func() map[string]setting {
	list := []setting{
		{name: "Port", check: portList, multiLine: true},
		{name: "ListenAddress", check: listenAddrs, multiLine: true},
		{name: "AddressFamily", check: enum("any", "inet", "inet6")},
		{name: "PermitRootLogin", check: enum("yes", "no", "prohibit-password", "forced-commands-only")},
		{name: "PubkeyAuthentication", check: yesNo},
		{name: "PasswordAuthentication", check: yesNo},
		{name: "KbdInteractiveAuthentication", check: yesNo},
		{name: "AuthenticationMethods", check: authMethods},
		{name: "MaxAuthTries", check: intRange(3, 10)},
		{name: "LoginGraceTime", check: intRange(10, 600)},
		{name: "MaxSessions", check: intRange(1, 1000)},
		{name: "MaxStartups", check: startups},
		{name: "ClientAliveInterval", check: intRange(0, 3600)},
		{name: "ClientAliveCountMax", check: intRange(0, 100)},
		{name: "X11Forwarding", check: yesNo},
		{name: "AllowAgentForwarding", check: yesNo},
		{name: "AllowTcpForwarding", check: enum("yes", "no", "all", "local", "remote")},
		{name: "PermitTunnel", check: enum("yes", "no", "point-to-point", "ethernet")},
		{name: "GatewayPorts", check: enum("yes", "no", "clientspecified")},
		{name: "AllowUsers", check: nameList(100)},
		{name: "DenyUsers", check: nameList(100)},
		{name: "AllowGroups", check: nameList(100)},
		{name: "DenyGroups", check: nameList(100)},
		{name: "UseDNS", check: yesNo},
		{name: "PrintMotd", check: yesNo},
		{name: "LogLevel", check: enum("QUIET", "FATAL", "ERROR", "INFO", "VERBOSE", "DEBUG")},
	}
	m := map[string]setting{}
	for _, s := range list {
		m[strings.ToLower(s.name)] = s
	}
	return m
}()

// readOnly are keywords the console shows and never changes.
var readOnly = map[string]bool{
	"ciphers": true, "kexalgorithms": true, "macs": true, "hostkey": true, "subsystem": true,
	"permitemptypasswords": true, "hostkeyalgorithms": true, "pubkeyacceptedalgorithms": true,
}

// Spec is the change asked for: keyword to values, matched without regard to
// case. No values removes the keyword from EasyRMM's drop-in.
type Spec map[string][]string

// normalise checks the spec and returns it with lower-case keywords.
func (s Spec) normalise() (Spec, error) {
	if len(s) == 0 {
		return nil, Fail("empty_change", "Nothing is changed.")
	}
	out := Spec{}
	for k, v := range s {
		lk := strings.ToLower(strings.TrimSpace(k))
		if readOnly[lk] {
			return nil, Fail("read_only_setting", k+" cannot be changed here.")
		}
		def, ok := settings[lk]
		if !ok {
			return nil, Fail("unknown_setting", "This setting is not one that can be changed here.")
		}
		clean := make([]string, 0, len(v))
		for _, x := range v {
			x = strings.TrimSpace(x)
			if x == "" || strings.ContainsAny(x, "\r\n\x00\t \"'#\\") {
				return nil, Fail("bad_value", "A value of "+def.name+" has a character that is not allowed.")
			}
			clean = append(clean, x)
		}
		if len(clean) > 0 {
			if msg := def.check(clean); msg != "" {
				return nil, Fail("bad_value", def.name+": "+msg)
			}
		}
		out[lk] = clean
	}
	return out, nil
}

// SpecSha is the digest of a normalised spec; the preview returns it and
// apply must carry the same one.
func SpecSha(s Spec) string {
	keys := make([]string, 0, len(s))
	for k := range s {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	h := sha256.New()
	for _, k := range keys {
		fmt.Fprintf(h, "%s=%s\n", k, strings.Join(s[k], "\x1f"))
	}
	return hex.EncodeToString(h.Sum(nil))
}

// dropIn is EasyRMM's drop-in as keywords (lower case) and values.
type dropIn map[string][]string

const dropInHeader = "# Managed by EasyRMM (ADR-0102). Change these settings in the console.\n"

func parseDropIn(data []byte) dropIn {
	d := dropIn{}
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		m := optionLine.FindStringSubmatch(line)
		if m == nil {
			continue
		}
		k := strings.ToLower(m[1])
		def, ok := settings[k]
		if !ok {
			continue
		}
		vals := strings.Fields(m[2])
		if def.multiLine {
			d[k] = append(d[k], vals...)
		} else {
			d[k] = vals
		}
	}
	return d
}

func (d dropIn) render() []byte {
	var keys []string
	for k, v := range d {
		if len(v) > 0 {
			keys = append(keys, k)
		}
	}
	sort.Strings(keys)
	var b strings.Builder
	b.WriteString(dropInHeader)
	for _, k := range keys {
		def := settings[k]
		if def.multiLine {
			for _, v := range d[k] {
				fmt.Fprintf(&b, "%s %s\n", def.name, v)
			}
		} else {
			fmt.Fprintf(&b, "%s %s\n", def.name, strings.Join(d[k], " "))
		}
	}
	return []byte(b.String())
}

func (d dropIn) merged(s Spec) dropIn {
	out := dropIn{}
	for k, v := range d {
		out[k] = v
	}
	for k, v := range s {
		if len(v) == 0 {
			delete(out, k)
		} else {
			out[k] = v
		}
	}
	return out
}

// Guard is one answer of the preview: a refusal, or a warning.
type Guard struct {
	Code    string `json:"code"`
	Message string `json:"message"`
	// Warn is true for what is shown and does not stop the change.
	Warn bool `json:"warn,omitempty"`
}

// DiffLine is a line of the drop-in that goes or comes.
type DiffLine struct {
	Op   string `json:"op"`
	Line string `json:"line"`
}

// Effect is one effective setting before and after.
type Effect struct {
	Key    string   `json:"key"`
	Before []string `json:"before"`
	After  []string `json:"after"`
	// Source is where the value after the change comes from.
	Source *Source `json:"source,omitempty"`
}

// Preview is the answer of config_preview.
type Preview struct {
	SpecSha string     `json:"specSha"`
	DropIn  string     `json:"dropIn"`
	Diff    []DiffLine `json:"diff"`
	Effects []Effect   `json:"effects"`
	Guards  []Guard    `json:"guards"`
	// Ports before and after.
	PortsBefore []int `json:"portsBefore"`
	PortsAfter  []int `json:"portsAfter"`
	// Include is true when the main file needs an Include line for the drop-in.
	Include bool `json:"addsInclude,omitempty"`
	// SocketOverride is true when ssh.socket needs an override for the ports.
	SocketOverride bool `json:"socketOverride,omitempty"`
	// Install is a package the change installs first (semanage).
	Install string `json:"install,omitempty"`
	// Refused is true when a guard stops the change.
	Refused bool `json:"refused"`

	// Not sent.
	plan *plan
}

type plan struct {
	spec       Spec
	merged     dropIn
	oldDropIn  []byte
	newDropIn  []byte
	mainOld    []byte
	mainNew    []byte
	unit       Unit
	valsBefore map[string][]string
	valsAfter  map[string][]string
	portsAfter []int
	newPorts   []int
	override   *socketOverride
	install    string
	semaPorts  []int
	scan       *ConfigScan
}

type socketOverride struct {
	path    string
	content []byte // nil: the file goes
}

type configParams struct {
	Action   string              `json:"action"`
	OpID     string              `json:"opId"`
	Settings map[string][]string `json:"settings"`
	// SpecSha is the digest the preview returned. The server's own change gate already holds an apply to a previewed
	// specification, so the catalog's parameters do not carry it: when it is given it must match.
	SpecSha string `json:"specSha"`
	Window  int    `json:"windowSeconds"`
}

func (e *Env) dropInPath() string { return filepath.Join(e.Etc, "ssh", "sshd_config.d", DropInName) }

// dropInCovered reports whether the main file includes the drop-in before
// its first Match block (an Include with a glob that matches it).
func dropInCovered(sshDir string, main []byte, dropInPath string) bool {
	for _, line := range strings.Split(string(main), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		m := optionLine.FindStringSubmatch(line)
		if m == nil {
			continue
		}
		switch strings.ToLower(m[1]) {
		case "match":
			return false
		case "include":
			for _, pat := range strings.Fields(m[2]) {
				if !filepath.IsAbs(pat) {
					pat = filepath.Join(sshDir, pat)
				}
				if ok, _ := filepath.Match(pat, dropInPath); ok {
					return true
				}
			}
		}
	}
	return false
}

func readIfExists(path string) []byte {
	b, err := os.ReadFile(path) //nolint:gosec // a fixed path under the ssh folder
	if err != nil {
		return nil
	}
	return b
}

// copyTree writes a private copy of the configuration into dst, with every
// Include that points into sshDir rewritten to point into the copy. Includes
// elsewhere (RHEL's crypto-policy back end) stay as they are. The drop-in and
// the main file are given as they will be after the change.
func copyTree(sshDir, dst string, mainText []byte, dropInPath string, dropInText []byte) error {
	dstFor := func(p string) string {
		rel, err := filepath.Rel(sshDir, p)
		if err != nil || strings.HasPrefix(rel, "..") {
			return ""
		}
		return filepath.Join(dst, rel)
	}
	copied := map[string]bool{}
	var rewrite func(text []byte, depth int) ([]byte, error)
	rewrite = func(text []byte, depth int) ([]byte, error) {
		if depth > 6 {
			return text, nil
		}
		lines := strings.Split(string(text), "\n")
		for i, line := range lines {
			t := strings.TrimSpace(line)
			m := optionLine.FindStringSubmatch(t)
			if m == nil || strings.HasPrefix(t, "#") || strings.ToLower(m[1]) != "include" {
				continue
			}
			var out []string
			for _, pat := range strings.Fields(m[2]) {
				abs := pat
				if !filepath.IsAbs(abs) {
					abs = filepath.Join(sshDir, abs)
				}
				to := dstFor(abs)
				if to == "" {
					out = append(out, pat)
					continue
				}
				out = append(out, to)
				matches, _ := filepath.Glob(abs)
				sort.Strings(matches)
				for _, src := range matches {
					if copied[src] || src == dropInPath {
						continue
					}
					copied[src] = true
					data := readIfExists(src)
					data, err := rewrite(data, depth+1)
					if err != nil {
						return nil, err
					}
					if err := os.MkdirAll(filepath.Dir(dstFor(src)), 0o700); err != nil {
						return nil, err
					}
					if err := os.WriteFile(dstFor(src), data, 0o600); err != nil {
						return nil, err
					}
				}
			}
			lines[i] = "Include " + strings.Join(out, " ")
		}
		return []byte(strings.Join(lines, "\n")), nil
	}
	main, err := rewrite(mainText, 0)
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(dst, "sshd_config"), main, 0o600); err != nil {
		return err
	}
	if len(dropInText) > 0 {
		to := dstFor(dropInPath)
		if err := os.MkdirAll(filepath.Dir(to), 0o700); err != nil {
			return err
		}
		return os.WriteFile(to, dropInText, 0o600)
	}
	return nil
}

// withInclude puts the drop-in's Include at the very top of the main file.
func withInclude(main []byte, dropInPath string) []byte {
	return append([]byte("Include "+dropInPath+"\n"), main...)
}

// splitListen splits an address with an optional port ("1.2.3.4", "1.2.3.4:22",
// "[::1]:22", "::1").
func splitListen(s string) (host, port string) {
	if strings.HasPrefix(s, "[") {
		if i := strings.Index(s, "]"); i > 0 {
			h := s[1:i]
			rest := strings.TrimPrefix(s[i+1:], ":")
			return h, rest
		}
	}
	if strings.Count(s, ":") == 1 {
		h, p, _ := strings.Cut(s, ":")
		return h, p
	}
	return s, ""
}

// generatorPaths are where the Ubuntu socket generator lives: with it, ssh.socket
// follows the Port lines of sshd_config by itself.
var generatorPaths = []string{
	"/usr/lib/systemd/system-generators/sshd-socket-generator",
	"/lib/systemd/system-generators/sshd-socket-generator",
}

func generatorPresent() bool {
	for _, p := range generatorPaths {
		if _, err := os.Stat(p); err == nil {
			return true
		}
	}
	return false
}

// socket plans the ssh.socket override that a socket-activated sshd needs
// for its ports, where no generator follows sshd_config.
func (pl *plan) socket(_ context.Context, e *Env, _ *Preview) {
	if pl.unit.Socket == "" || generatorPresent() {
		return
	}
	path := filepath.Join(e.Etc, "systemd", "system", pl.unit.Socket+".d", "10-easyrmm-ssh.conf")
	_, hasPort := pl.merged["port"]
	_, hasAddr := pl.merged["listenaddress"]
	_, hasFam := pl.merged["addressfamily"]
	if !hasPort && !hasAddr && !hasFam {
		if _, err := os.Lstat(path); err == nil {
			pl.override = &socketOverride{path: path}
		}
		return
	}
	hosts := []string{}
	for _, l := range pl.merged["listenaddress"] {
		h, _ := splitListen(l)
		hosts = append(hosts, h)
	}
	if len(hosts) == 0 {
		fam := "any"
		if f := pl.merged["addressfamily"]; len(f) > 0 {
			fam = f[0]
		}
		if fam != "inet6" {
			hosts = append(hosts, "0.0.0.0")
		}
		if fam != "inet" {
			hosts = append(hosts, "::")
		}
	}
	var b strings.Builder
	b.WriteString(dropInHeader + "[Socket]\nListenStream=\n")
	for _, p := range pl.portsAfter {
		for _, h := range hosts {
			if strings.Contains(h, ":") {
				h = "[" + h + "]"
			}
			fmt.Fprintf(&b, "ListenStream=%s:%d\n", h, p)
		}
	}
	pl.override = &socketOverride{path: path, content: []byte(b.String())}
}

// effectiveEqual reports whether sshd's own reading of a keyword (-T) matches
// what was asked for.
func effectiveEqual(key string, want, got []string) bool {
	norm := func(v []string) []string {
		out := make([]string, 0, len(v))
		for _, x := range v {
			x = strings.ToLower(x)
			switch x {
			case "without-password":
				x = "prohibit-password"
			}
			out = append(out, x)
		}
		sort.Strings(out)
		return out
	}
	switch key {
	case "port":
		a, b := norm(want), norm(got)
		return strings.Join(a, " ") == strings.Join(b, " ")
	case "listenaddress":
		hosts := func(v []string) string {
			set := map[string]bool{}
			for _, x := range v {
				h, _ := splitListen(x)
				set[strings.ToLower(h)] = true
			}
			var l []string
			for h := range set {
				l = append(l, h)
			}
			sort.Strings(l)
			return strings.Join(l, " ")
		}
		return hosts(want) == hosts(got)
	case "maxstartups":
		if len(want) == 1 && len(got) == 1 && !strings.Contains(want[0], ":") {
			return got[0] == want[0] || strings.HasPrefix(got[0], want[0]+":")
		}
	case "allowtcpforwarding":
		a, b := norm(want), norm(got)
		if len(a) == 1 && a[0] == "all" {
			a[0] = "yes"
		}
		return strings.Join(a, " ") == strings.Join(b, " ")
	}
	return strings.Join(norm(want), " ") == strings.Join(norm(got), " ")
}

func diffDropIn(old, new []byte) []DiffLine {
	lines := func(b []byte) []string {
		var out []string
		for _, l := range strings.Split(string(b), "\n") {
			if l = strings.TrimSpace(l); l != "" && !strings.HasPrefix(l, "#") {
				out = append(out, l)
			}
		}
		return out
	}
	o, n := lines(old), lines(new)
	in := func(l []string, x string) bool {
		for _, y := range l {
			if y == x {
				return true
			}
		}
		return false
	}
	out := []DiffLine{}
	for _, l := range o {
		if !in(n, l) {
			out = append(out, DiffLine{Op: "-", Line: l})
		}
	}
	for _, l := range n {
		if !in(o, l) {
			out = append(out, DiffLine{Op: "+", Line: l})
		}
	}
	return out
}

// buildPlan reads the computer and works out the change and its guards. It
// writes only inside a private folder it removes before it returns.
func buildPlan(ctx context.Context, e *Env, raw Spec) (*Preview, error) {
	spec, err := raw.normalise()
	if err != nil {
		return nil, err
	}
	if e.sshd() == "" {
		return nil, Fail("no_sshd", "OpenSSH server is not installed on this computer.")
	}
	if hasSystemd() != nil {
		return nil, Fail("container", "There is no systemd here, so a change could not be reverted. Nothing is changed.")
	}
	sshDir := filepath.Join(e.Etc, "ssh")
	scan := ScanConfig(sshDir)
	for k := range spec {
		for _, h := range scan.HardeningKeys() {
			if h == k {
				return nil, Fail("managed_by_hardening", settings[k].name+" is set by EasyRMM hardening. Change it there.")
			}
		}
	}
	_, before, err := EffectiveConfig(ctx, e, "", "", "")
	if err != nil {
		return nil, err
	}
	pl := &plan{spec: spec, valsBefore: before, scan: scan}
	pl.unit = FindUnit(ctx, e)
	dropPath := e.dropInPath()
	pl.oldDropIn = readIfExists(dropPath)
	pl.merged = parseDropIn(pl.oldDropIn).merged(spec)
	pl.newDropIn = pl.merged.render()
	if len(pl.merged) == 0 {
		pl.newDropIn = nil
	}
	pl.mainOld = readIfExists(filepath.Join(sshDir, "sshd_config"))
	pl.mainNew = pl.mainOld
	pv := &Preview{SpecSha: SpecSha(spec), plan: pl, Guards: []Guard{}, PortsBefore: Ports(before)}
	if len(pl.newDropIn) > 0 && !dropInCovered(sshDir, pl.mainOld, dropPath) {
		pl.mainNew = withInclude(pl.mainOld, dropPath)
		pv.Include = true
	}
	pv.DropIn = string(pl.newDropIn)
	pv.Diff = diffDropIn(pl.oldDropIn, pl.newDropIn)

	tmpDir, err := os.MkdirTemp("", "easyrmm-ssh-preview-")
	if err != nil {
		return nil, Fail("internal", "A private folder for the test could not be made.")
	}
	defer os.RemoveAll(tmpDir)
	if err := copyTree(sshDir, tmpDir, pl.mainNew, dropPath, pl.newDropIn); err != nil {
		return nil, Fail("internal", "The configuration could not be copied for the test.")
	}
	ensureRunSSHD(e)
	cfg := filepath.Join(tmpDir, "sshd_config")
	hide := func(s string) string { return strings.ReplaceAll(s, tmpDir, "(preview)") }
	out, err := e.Run(ctx, e.sshd(), "-t", "-f", cfg)
	if err != nil {
		return nil, Fail("sshd_failed", "sshd could not be run.")
	}
	if out.Code != 0 {
		return nil, Fail("sshd_invalid", "sshd rejects the result: "+clean(hide(firstLine(out.Stderr)), 200))
	}
	after, err := effectiveFrom(ctx, e, cfg, "", "")
	if err != nil {
		return nil, err
	}
	pl.valsAfter = after
	pl.portsAfter = Ports(after)
	pv.PortsAfter = pl.portsAfter
	pv.Effects = effects(before, after, spec, scan, pl.merged, dropPath, pl.mainNew)

	// overridden: sshd's own reading must be what was asked for.
	var over []string
	for k, want := range spec {
		if len(want) == 0 {
			continue
		}
		if !effectiveEqual(k, want, after[k]) {
			over = append(over, settings[k].name)
		}
	}
	sort.Strings(over)
	if len(over) > 0 {
		pv.add("overridden", settings[strings.ToLower(over[0])].name+
			": another line in the configuration wins or adds to it ("+strings.Join(over, ", ")+"). The preview shows where it is set.", false)
	}
	pl.guards(ctx, e, pv, cfg)
	for _, g := range pv.Guards {
		if !g.Warn {
			pv.Refused = true
		}
	}
	pv.Install, pv.SocketOverride = pl.install, pl.override != nil && pl.override.content != nil
	return pv, nil
}

func (pv *Preview) add(code, msg string, warn bool) {
	pv.Guards = append(pv.Guards, Guard{Code: code, Message: msg, Warn: warn})
}

func effectiveFrom(ctx context.Context, e *Env, cfg, user, addr string) (map[string][]string, error) {
	args := []string{"-T", "-f", cfg}
	if user != "" {
		args = append(args, "-C", "user="+user+",host=localhost,addr="+orDefault(addr, "127.0.0.1"))
	}
	out, err := e.Run(ctx, e.sshd(), args...)
	if err != nil {
		return nil, Fail("sshd_failed", "sshd could not be run.")
	}
	if out.Code != 0 {
		return nil, Fail("sshd_invalid", "sshd rejects the result: "+clean(firstLine(out.Stderr), 200))
	}
	_, vals := parseT(out.Stdout)
	return vals, nil
}

// effects lists the changed settings, with where the new value comes from.
func effects(before, after map[string][]string, spec Spec, scan *ConfigScan, merged dropIn, dropPath string, mainNew []byte) []Effect {
	keys := map[string]bool{}
	for k := range spec {
		keys[k] = true
	}
	for k := range before {
		if !equalStrings(before[k], after[k]) {
			keys[k] = true
		}
	}
	for k := range after {
		if !equalStrings(before[k], after[k]) {
			keys[k] = true
		}
	}
	var names []string
	for k := range keys {
		names = append(names, k)
	}
	sort.Strings(names)
	var out []Effect
	for _, k := range names {
		ef := Effect{Key: k, Before: before[k], After: after[k]}
		if v, ours := merged[k]; ours && len(v) > 0 {
			ef.Source = &Source{File: dropPath}
		} else if src := scan.Sources[k]; len(src) > 0 {
			s := src[0]
			ef.Source = &s
		}
		out = append(out, ef)
	}
	return out
}

func equalStrings(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// guards runs the refusals that need the computer: the ports, the addresses,
// who can still sign in, who is signed in now.
func (pl *plan) guards(ctx context.Context, e *Env, pv *Preview, cfg string) {
	spec := pl.spec
	// address_not_here
	for _, a := range spec["listenaddress"] {
		h, perr := parseListen(a)
		if perr != "" {
			pv.add("address_not_here", perr, false)
			continue
		}
		if !addressHere(h) {
			pv.add("address_not_here", a+" is not an address of this computer.", false)
		}
	}
	// New ports: a firewall must let them in, and SELinux must know them.
	for _, p := range pl.portsAfter {
		if containsInt(pv.PortsBefore, p) {
			continue
		}
		pl.newPorts = append(pl.newPorts, p)
		if fw := firewallAllows(ctx, e, p); fw.Active && !fw.Allowed {
			pv.add("port_not_allowed", fmt.Sprintf("The firewall (%s) does not allow TCP port %d. Add a rule for it first.", fw.Manager, p), false)
		}
	}
	pl.selinux(ctx, e, pv)
	pl.socket(ctx, e, pv)
	pl.signIn(ctx, e, pv, cfg)
	if len(pl.newPorts) > 0 || len(pv.PortsBefore) != len(pl.portsAfter) {
		sess := currentSessions(ctx, e)
		for _, s := range sess {
			if !containsInt(pl.portsAfter, s.LocalPort) {
				pv.add("session_port_moves", fmt.Sprintf("Sign-ins on port %d keep running, but new ones must use %s.", s.LocalPort, joinInts(pl.portsAfter)), true)
				break
			}
		}
	}
}

func containsInt(l []int, n int) bool {
	for _, x := range l {
		if x == n {
			return true
		}
	}
	return false
}

func joinInts(l []int) string {
	s := make([]string, len(l))
	for i, n := range l {
		s[i] = strconv.Itoa(n)
	}
	return strings.Join(s, ", ")
}

func currentSessions(ctx context.Context, e *Env) []Session {
	out, err := e.Run(ctx, "ss", "-H", "-t", "-n", "-p", "state", "established")
	if err != nil {
		return nil
	}
	return parseSS(out.Stdout, sessionTitle)
}

// signIn checks that after the change an administrator can still sign in
// (no_way_in), and that the people signed in now are not shut out
// (would_cut_session). Match blocks count: every check asks sshd -T -C for
// the user and the address.
func (pl *plan) signIn(ctx context.Context, e *Env, pv *Preview, cfg string) {
	accts := ReadAccounts(e.Etc, e.Now().Unix()/86400)
	sessions := currentSessions(ctx, e)
	addrs := []string{"127.0.0.1"}
	for _, s := range sessions {
		if s.Peer != "" && !containsStr(addrs, s.Peer) && len(addrs) < 8 {
			addrs = append(addrs, s.Peer)
		}
	}
	type key struct{ user, addr string }
	cache := map[key]bool{}
	can := func(a Account, addr string) bool {
		k := key{a.Name, addr}
		if v, ok := cache[k]; ok {
			return v
		}
		vals, err := effectiveFrom(ctx, e, cfg, a.Name, addr)
		if err != nil {
			cache[k] = false
			return false
		}
		keys, _ := UserKeys(a)
		n := 0
		for _, kk := range keys {
			if !kk.Unparsable {
				n++
			}
		}
		ok := CanSignIn(vals, a, n)
		cache[k] = ok
		return ok
	}
	anyAdmin := false
	admins := 0
	for _, a := range accts {
		if !a.Admin || !a.Login || a.Expired {
			continue
		}
		if admins++; admins > 20 {
			break
		}
		for _, addr := range addrs {
			if can(a, addr) {
				anyAdmin = true
				break
			}
		}
		if anyAdmin {
			break
		}
	}
	if !anyAdmin {
		pv.add("no_way_in", "After this change no administrator could sign in over SSH (counting Match blocks).", false)
	}
	for _, s := range sessions {
		if s.User == "" {
			continue
		}
		a, ok := find(accts, s.User)
		if !ok {
			continue
		}
		if !can(a, orDefault(s.Peer, "127.0.0.1")) {
			pv.add("would_cut_session", s.User+" is signed in from "+s.Peer+" and could not sign in again after this change.", false)
		}
	}
}

func containsStr(l []string, s string) bool {
	for _, x := range l {
		if x == s {
			return true
		}
	}
	return false
}

// CanSignIn says whether an account can get in over SSH with the effective
// settings vals (taken for this user and address): the allow lists, root's
// rule, and at least one method it can pass, which AuthenticationMethods may
// combine. keyCount is how many usable keys its authorized_keys file holds.
func CanSignIn(vals map[string][]string, a Account, keyCount int) bool {
	if !Allowed(vals, a) {
		return false
	}
	val := func(k string) string {
		if v := vals[k]; len(v) > 0 {
			return strings.ToLower(v[0])
		}
		return ""
	}
	rootNoPassword := false
	if a.UID == 0 {
		switch val("permitrootlogin") {
		case "yes":
		case "prohibit-password", "without-password":
			rootNoPassword = true
		default:
			return false
		}
	}
	cmd := val("authorizedkeyscommand")
	have := map[string]bool{
		"publickey":            val("pubkeyauthentication") != "no" && (keyCount > 0 || (cmd != "" && cmd != "none")),
		"password":             val("passwordauthentication") == "yes" && !a.Locked && !rootNoPassword,
		"keyboard-interactive": (val("kbdinteractiveauthentication") == "yes" || val("challengeresponseauthentication") == "yes") && !a.Locked && !rootNoPassword,
	}
	am := vals["authenticationmethods"]
	if len(am) == 0 || (len(am) == 1 && (am[0] == "any" || am[0] == "")) {
		return have["publickey"] || have["password"] || have["keyboard-interactive"]
	}
	for _, alt := range am {
		ok := true
		for _, m := range strings.Split(alt, ",") {
			m = strings.TrimSuffix(m, ":bsdauth")
			if !have[m] {
				ok = false
				break
			}
		}
		if ok {
			return true
		}
	}
	return false
}

// ---- actions ----

func configPreview(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	var p configParams
	if err := Decode(raw, &p); err != nil {
		return nil, err
	}
	pv, err := buildPlan(ctx, e, Spec(p.Settings))
	if err != nil {
		return nil, err
	}
	return pv, nil
}

var opIDRe = regexp.MustCompile(`^[0-9a-fA-F-]{8,64}$`)

// runRV runs a keep-or-revert function with the library and gives its result
// line. Arguments reach the function as "$@".
func runRV(ctx context.Context, e *Env, body string, args ...string) (linuxrevert.Result, string) {
	all := append([]string{"-c", linuxrevert.Script(body), "sh"}, args...)
	out, err := e.Run(ctx, "/bin/sh", all...)
	if err != nil {
		return linuxrevert.Result{Code: "revert_unavailable", Detail: "the shell could not be run"}, ""
	}
	r, ok := linuxrevert.ParseResult(out.Stdout)
	if !ok {
		return linuxrevert.Result{Code: "revert_unavailable", Detail: clean(firstLine(out.Stderr), 200)}, out.Stdout
	}
	return r, out.Stdout
}

func armFail(r linuxrevert.Result) error {
	switch r.Code {
	case "revert_pending":
		return Fail("revert_pending", "Another change on this computer is waiting to be kept or reverted.")
	case "container":
		return Fail("container", "This is a container, so a change could not be reverted. Nothing is changed.")
	case "bad_args", "bad_file":
		return Fail("internal", "The change could not be armed ("+r.Code+").")
	}
	return Fail("revert_unavailable", "The change could not be armed, so nothing is changed. "+clean(r.Detail, 160))
}

func windowOf(w int) (int, error) {
	if w == 0 {
		return defaultWindow, nil
	}
	if w < minWindow || w > maxWindow {
		return 0, Fail("bad_params", "The window is "+strconv.Itoa(minWindow)+" to "+strconv.Itoa(maxWindow)+" seconds.")
	}
	return w, nil
}

// revertNow takes an armed change back. The result says what the computer
// holds afterwards.
func revertNow(ctx context.Context, e *Env, op string) string {
	r, _ := runRV(ctx, e, `rv_revert_now "$1"`, op)
	return r.Code
}

func configApply(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	var p configParams
	if err := Decode(raw, &p); err != nil {
		return nil, err
	}
	if !opIDRe.MatchString(p.OpID) {
		return nil, Fail("bad_params", "The operation ID is not valid.")
	}
	win, err := windowOf(p.Window)
	if err != nil {
		return nil, err
	}
	writeMu.Lock()
	defer writeMu.Unlock()
	if c := OpenChange(e); c != nil {
		return nil, Fail("revert_pending", "Another change on this computer is waiting to be kept or reverted.")
	}
	pv, err := buildPlan(ctx, e, Spec(p.Settings))
	if err != nil {
		return nil, err
	}
	if p.SpecSha != "" && p.SpecSha != pv.SpecSha {
		return nil, Fail("preview_required", "The change is not the one that was previewed.")
	}
	for _, g := range pv.Guards {
		if !g.Warn {
			return nil, Fail(g.Code, g.Message)
		}
	}
	pl := pv.plan
	files := []string{e.dropInPath()}
	if pv.Include {
		files = append(files, filepath.Join(e.Etc, "ssh", "sshd_config"))
	}
	if pl.override != nil {
		files = append(files, pl.override.path)
	}
	args := append([]string{p.OpID, ChangeModule, strconv.Itoa(win), "sshd"}, files...)
	r, _ := runRV(ctx, e, `rv_arm "$@"`, args...)
	if r.Code != "armed" {
		return nil, armFail(r)
	}
	fail := func(code, msg string) (any, error) {
		_ = revertNow(ctx, e, p.OpID)
		return nil, Fail(code, msg)
	}
	// From here the change is armed: any failure puts everything back.
	if pl.install != "" {
		if msg := e.installSemanage(ctx, pl.install); msg != "" {
			return fail("selinux_port", msg)
		}
	}
	for _, port := range pl.semaPorts {
		// Recorded first, so a revert takes the label out even if the add
		// is interrupted.
		if out, err := e.Run(ctx, "/bin/sh", "-c", linuxrevert.Script(`rv_record "$1" ssh.semanage "$2"`), "sh", p.OpID, strconv.Itoa(port)); err != nil || out.Code != 0 {
			return fail("revert_unavailable", "The label could not be recorded for the revert. The change is back as it was.")
		}
		if msg := e.semanageAdd(ctx, port); msg != "" {
			return fail("selinux_port", msg)
		}
	}
	if len(pl.newDropIn) == 0 {
		// Nothing of EasyRMM's is left: the drop-in goes (the revert has its text).
		if err := os.Remove(e.dropInPath()); err != nil && !os.IsNotExist(err) {
			return fail("write_failed", "The drop-in could not be removed.")
		}
	} else if err := writeSystemFile(e.dropInPath(), pl.newDropIn, 0o644); err != nil {
		return fail("write_failed", "The drop-in could not be written.")
	}
	if pv.Include {
		if err := writeSystemFile(filepath.Join(e.Etc, "ssh", "sshd_config"), pl.mainNew, 0); err != nil {
			return fail("write_failed", "The main sshd_config could not be written.")
		}
	}
	if pl.override != nil {
		if pl.override.content == nil {
			_ = os.Remove(pl.override.path)
		} else if err := writeSystemFile(pl.override.path, pl.override.content, 0o644); err != nil {
			return fail("write_failed", "The socket override could not be written.")
		}
	}
	touched := append([]string{}, files...)
	if w := e.restorecon(ctx, existing(touched)...); w != "" {
		return fail("selinux_labels", "The files could not be labeled for SELinux.")
	}
	ensureRunSSHD(e)
	if out, err := e.Run(ctx, e.sshd(), "-t"); err != nil || out.Code != 0 {
		return fail("sshd_invalid", "sshd rejected the written configuration; it is back as it was.")
	}
	if msg := e.reloadSSHD(ctx, pl.unit, pl.override != nil || pl.socketPortsChanged(pv)); msg != "" {
		return fail("reload_failed", msg)
	}
	// Self-check: read it back, and connect to every port.
	keys, vals, err := EffectiveConfig(ctx, e, "", "", "")
	_ = keys
	if err != nil {
		return fail("probe_failed", "sshd cannot read its configuration after the change; it is back as it was.")
	}
	for k, want := range pl.spec {
		if len(want) > 0 && !effectiveEqual(k, want, vals[k]) {
			return fail("overridden", settings[k].name+" is not what sshd reads after the change; it is back as it was.")
		}
	}
	ports := Ports(vals)
	probes := probePorts(ctx, e, vals, ports, nil)
	for _, pr := range probes {
		if !pr.Banner {
			return fail("probe_failed", fmt.Sprintf("Nothing answers with an SSH banner on port %d; the change is back as it was.", pr.Port))
		}
	}
	st := changeRecord(e, p.OpID)
	return applied{OpID: p.OpID, State: "armed", Deadline: st.Deadline, Window: win, Ports: ports, Probes: probes, Effects: pv.Effects}, nil
}

// applied is config_apply's answer inside the agent; wire.go turns it into the server's Applied.
type applied struct {
	OpID     string      `json:"opId"`
	State    string      `json:"state"`
	Deadline string      `json:"deadlineUtc"`
	Window   int         `json:"windowSeconds"`
	Ports    []int       `json:"ports"`
	Probes   []PortProbe `json:"probes"`
	Effects  []Effect    `json:"effects"`
}

func existing(paths []string) []string {
	var out []string
	for _, p := range paths {
		if _, err := os.Lstat(p); err == nil {
			out = append(out, p)
		}
	}
	return out
}

func (pl *plan) socketPortsChanged(pv *Preview) bool {
	return pl.unit.Socket != "" && !equalInts(pv.PortsBefore, pv.PortsAfter)
}

func equalInts(a, b []int) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// reloadSSHD makes sshd read its configuration. A socket-activated sshd whose
// ports changed needs the socket restarted; that leaves sessions running.
func (e *Env) reloadSSHD(ctx context.Context, u Unit, socketChanged bool) string {
	svc := orDefault(u.Name, "ssh") + ".service"
	if u.Socket != "" && socketChanged {
		_, _ = e.Run(ctx, "systemctl", "daemon-reload")
		if out, err := e.Run(ctx, "systemctl", "restart", u.Socket); err != nil || out.Code != 0 {
			return "The socket did not restart; the change is back as it was."
		}
		// sshd itself keeps running with its sessions; a service that is up
		// reads its configuration again.
		if u.Active {
			_, _ = e.Run(ctx, "systemctl", "reload", svc)
		}
		return ""
	}
	if !u.Active && u.Socket != "" {
		// Socket-activated and idle: the next connection reads the new
		// configuration.
		return ""
	}
	if out, err := e.Run(ctx, "systemctl", "reload", svc); err != nil || out.Code != 0 {
		if out, err := e.Run(ctx, "systemctl", "restart", svc); err != nil || out.Code != 0 {
			return "sshd did not reload; the change is back as it was."
		}
	}
	return ""
}

// writeSystemFile replaces a file atomically. A mode of 0 keeps the mode and
// owner of the file it replaces (or 0644 root for a new one). A symlink in the
// way is refused.
func writeSystemFile(path string, data []byte, mode os.FileMode) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil { //nolint:gosec // /etc/ssh/sshd_config.d is world-readable
		return err
	}
	uid, gid := -1, -1
	if st, err := os.Lstat(path); err == nil {
		if st.Mode()&os.ModeSymlink != 0 || !st.Mode().IsRegular() {
			return fmt.Errorf("not a regular file")
		}
		if mode == 0 {
			mode = st.Mode().Perm()
		}
		if sys, ok := st.Sys().(*syscall.Stat_t); ok {
			uid, gid = int(sys.Uid), int(sys.Gid)
		}
	}
	if mode == 0 {
		mode = 0o644
	}
	tmp := path + ".easyrmm-tmp"
	_ = os.Remove(tmp)
	f, err := os.OpenFile(tmp, os.O_WRONLY|os.O_CREATE|os.O_EXCL|syscall.O_NOFOLLOW, 0o600) //nolint:gosec // beside the file it replaces
	if err != nil {
		return err
	}
	ok := false
	defer func() {
		if !ok {
			_ = os.Remove(tmp)
		}
	}()
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return err
	}
	if uid >= 0 {
		_ = f.Chown(uid, gid)
	}
	if err := f.Chmod(mode); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		return err
	}
	ok = true
	return nil
}

// ---- keep, revert, restart ----

type changeInfo struct {
	State    string
	Kind     string
	Module   string
	Deadline string
}

// changeRecord reads a change's record from the folder; State is empty when
// there is none.
func changeRecord(e *Env, op string) changeInfo {
	var c changeInfo
	if !opIDRe.MatchString(op) {
		return c
	}
	if b, err := os.ReadFile(filepath.Join(e.ChangeDir, op, "state")); err == nil { //nolint:gosec // op is hex and dashes
		c.State = strings.TrimSpace(string(b))
	}
	if b, err := os.ReadFile(filepath.Join(e.ChangeDir, op, "meta")); err == nil { //nolint:gosec // op is hex and dashes
		for _, l := range strings.Split(string(b), "\n") {
			k, v, ok := strings.Cut(l, "=")
			if !ok {
				continue
			}
			switch k {
			case "kind":
				c.Kind = v
			case "module":
				c.Module = v
			case "deadlineUtc":
				c.Deadline = v
			}
		}
	}
	return c
}

type opParams struct {
	Action string `json:"action"`
	OpID   string `json:"opId"`
}

func ownChange(e *Env, raw json.RawMessage) (opParams, changeInfo, error) {
	var p opParams
	if err := Decode(raw, &p); err != nil {
		return p, changeInfo{}, err
	}
	if !opIDRe.MatchString(p.OpID) {
		return p, changeInfo{}, Fail("bad_params", "The operation ID is not valid.")
	}
	c := changeRecord(e, p.OpID)
	if c.State == "" {
		return p, c, Fail("unknown_change", "This computer has no record of that change.")
	}
	if c.Module != ChangeModule {
		return p, c, Fail("wrong_module", "That change was not made by the SSH manager.")
	}
	return p, c, nil
}

func changeKeep(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	p, c, err := ownChange(e, raw)
	if err != nil {
		return nil, err
	}
	writeMu.Lock()
	defer writeMu.Unlock()
	if c.State == "armed" {
		// A new connection must work before the change is kept.
		_, vals, err := EffectiveConfig(ctx, e, "", "", "")
		ok := err == nil
		var probes []PortProbe
		if ok {
			probes = probePorts(ctx, e, vals, Ports(vals), nil)
			for _, pr := range probes {
				ok = ok && pr.Banner
			}
		}
		if !ok {
			_ = revertNow(ctx, e, p.OpID)
			return nil, Fail("probe_failed", "A new connection to sshd does not work, so the change was reverted.")
		}
	}
	r, _ := runRV(ctx, e, `rv_keep "$1"`, p.OpID)
	switch r.Code {
	case "kept":
		return map[string]any{"opId": p.OpID, "state": "kept"}, nil
	case "already_reverted":
		return map[string]any{"opId": p.OpID, "state": "already_reverted", "detail": clean(r.Detail, 40)}, nil
	case "unknown":
		return nil, Fail("unknown_change", "This computer has no record of that change.")
	}
	return nil, Fail("keep_failed", "The change could not be kept ("+clean(r.Code, 40)+").")
}

func changeRevert(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	p, _, err := ownChange(e, raw)
	if err != nil {
		return nil, err
	}
	writeMu.Lock()
	defer writeMu.Unlock()
	switch code := revertNow(ctx, e, p.OpID); code {
	case "reverted":
		return map[string]any{"opId": p.OpID, "state": "reverted"}, nil
	case "already_kept":
		return map[string]any{"opId": p.OpID, "state": "kept"}, nil
	}
	return nil, Fail("revert_failed", "The revert did not finish. See the change's record on the computer.")
}

func serviceRestart(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	var p struct {
		Action string `json:"action"`
		// Unit is "service" or "socket" (the default is what is running).
		Unit string `json:"unit"`
	}
	if err := Decode(raw, &p); err != nil {
		return nil, err
	}
	if e.sshd() == "" {
		return nil, Fail("no_sshd", "OpenSSH server is not installed on this computer.")
	}
	if hasSystemd() != nil {
		return nil, Fail("container", "There is no systemd here.")
	}
	writeMu.Lock()
	defer writeMu.Unlock()
	if OpenChange(e) != nil {
		return nil, Fail("revert_pending", "Another change on this computer is waiting to be kept or reverted.")
	}
	ensureRunSSHD(e)
	if out, err := e.Run(ctx, e.sshd(), "-t"); err != nil || out.Code != 0 {
		return nil, Fail("sshd_invalid", "sshd rejects its configuration, so it is not restarted.")
	}
	u := FindUnit(ctx, e)
	target := orDefault(u.Name, "ssh") + ".service"
	switch p.Unit {
	case "", "auto":
		if u.Socket != "" && !u.Active {
			target = u.Socket
		}
	case "service":
	case "socket":
		if u.Socket == "" {
			return nil, Fail("no_socket", "sshd is not socket-activated here.")
		}
		target = u.Socket
	default:
		return nil, Fail("bad_params", "Unit is service or socket.")
	}
	if out, err := e.Run(ctx, "systemctl", "restart", target); err != nil || out.Code != 0 {
		return nil, Fail("restart_failed", "The restart failed.")
	}
	_, vals, err := EffectiveConfig(ctx, e, "", "", "")
	if err != nil {
		return nil, err
	}
	probes := probePorts(ctx, e, vals, Ports(vals), nil)
	for _, pr := range probes {
		if !pr.Banner {
			return nil, Fail("probe_failed", fmt.Sprintf("Nothing answers with an SSH banner on port %d after the restart.", pr.Port))
		}
	}
	return map[string]any{"restarted": target, "probes": probes}, nil
}

// Seams for tests.
var (
	hasSystemd   = systemdPresent
	sessionTitle = procTitle
)

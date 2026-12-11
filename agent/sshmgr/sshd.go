package sshmgr

import (
	"bufio"
	"context"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
)

// Reading sshd: the effective settings from `sshd -T`, where each came from,
// Match blocks, socket activation and the open change. Nothing here writes.

// HardeningDropIn is the file EasyRMM's hardening writes; its keys are
// read-only to the SSH manager.
const HardeningDropIn = "00-easyrmm-hardening.conf"

// Setting is one effective sshd setting.
type Setting struct {
	Key    string   `json:"key"`
	Values []string `json:"values"`
	// Sources are the files and lines that set it (first wins in sshd, except
	// for the keys that accumulate). Empty for a built-in default.
	Sources []Source `json:"sources,omitempty"`
}

// Source is a place in a configuration file.
type Source struct {
	File string `json:"file"`
	Line int    `json:"line"`
}

// MatchBlock is a Match line of the configuration.
type MatchBlock struct {
	Source
	Criteria string `json:"criteria"`
}

// Unit describes how sshd is started on this computer.
type Unit struct {
	// Name is "ssh" or "sshd" (the service).
	Name    string `json:"name"`
	Active  bool   `json:"active"`
	Enabled bool   `json:"enabled"`
	// Socket is "ssh.socket" or "sshd.socket" when socket activation is
	// active; empty otherwise.
	Socket string `json:"socket,omitempty"`
}

// Change is the open keep-or-revert record, if any.
type Change struct {
	OpID     string `json:"opId"`
	State    string `json:"state"`
	Module   string `json:"module,omitempty"`
	Deadline string `json:"deadline,omitempty"`
}

var sshdPaths = []string{"/usr/sbin/sshd", "/usr/local/sbin/sshd", "/sbin/sshd", "/usr/bin/sshd"}

// sshdBinary finds sshd.
func sshdBinary() string {
	for _, p := range sshdPaths {
		if st, err := os.Stat(p); err == nil && !st.IsDir() {
			return p
		}
	}
	return ""
}

// ensureRunSSHD makes /run/sshd: a socket-activated sshd has none until it
// first runs, and sshd -t and -T refuse without it (Ubuntu 24.04).
func ensureRunSSHD(e *Env) {
	_ = os.MkdirAll(filepath.Join(e.RunDir, "sshd"), 0o755) //nolint:gosec // sshd needs /run/sshd world-searchable
}

// parseT reads `sshd -T`: lower-case keyword, then its values. A keyword that
// repeats (port, hostkey, listenaddress) keeps every value in order.
func parseT(out string) (keys []string, vals map[string][]string) {
	vals = map[string][]string{}
	sc := bufio.NewScanner(strings.NewReader(out))
	sc.Buffer(make([]byte, 64<<10), 1<<20)
	for sc.Scan() {
		k, v, _ := strings.Cut(strings.TrimSpace(sc.Text()), " ")
		if k == "" {
			continue
		}
		k = strings.ToLower(k)
		if _, seen := vals[k]; !seen {
			keys = append(keys, k)
		}
		vals[k] = append(vals[k], strings.TrimSpace(v))
	}
	return keys, vals
}

// EffectiveConfig is sshd's own reading of its configuration. user, host and
// addr, when set, make Match blocks apply (`sshd -T -C`).
func EffectiveConfig(ctx context.Context, e *Env, user, host, addr string) (keys []string, vals map[string][]string, err error) {
	bin := e.sshd()
	if bin == "" {
		return nil, nil, Fail("no_sshd", "OpenSSH server is not installed.")
	}
	ensureRunSSHD(e)
	args := []string{"-T"}
	if user != "" {
		args = append(args, "-C", "user="+user+",host="+orDefault(host, "localhost")+",addr="+orDefault(addr, "127.0.0.1"))
	}
	out, err := e.Run(ctx, bin, args...)
	if err != nil {
		return nil, nil, Fail("sshd_failed", "sshd could not be run.")
	}
	if out.Code != 0 {
		return nil, nil, Fail("sshd_invalid", "sshd rejects its configuration: "+clean(firstLine(out.Stderr), 200))
	}
	keys, vals = parseT(out.Stdout)
	return keys, vals, nil
}

func orDefault(s, d string) string {
	if s == "" {
		return d
	}
	return s
}

func firstLine(s string) string {
	l, _, _ := strings.Cut(strings.TrimSpace(s), "\n")
	return l
}

var optionLine = regexp.MustCompile(`^([A-Za-z0-9]+)(?:[ \t]+|[ \t]*=[ \t]*)(.*)$`)

// ConfigScan is the configuration read as text: where each keyword is set and
// the Match blocks. It follows Include lines. It does not decide anything
// (sshd -T does); it explains.
type ConfigScan struct {
	Sources map[string][]Source
	Matches []MatchBlock
	// Files are the files read, in order.
	Files []string
}

// ScanConfig reads sshd_config and what it includes.
func ScanConfig(sshDir string) *ConfigScan {
	s := &ConfigScan{Sources: map[string][]Source{}}
	s.scan(sshDir, filepath.Join(sshDir, "sshd_config"), 0)
	return s
}

func (s *ConfigScan) scan(sshDir, path string, depth int) {
	if depth > 8 {
		return
	}
	f, err := os.Open(path) //nolint:gosec // an sshd configuration file named by Include
	if err != nil {
		return
	}
	defer f.Close()
	s.Files = append(s.Files, path)
	inMatch := false
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64<<10), 1<<20)
	for n := 1; sc.Scan(); n++ {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		m := optionLine.FindStringSubmatch(line)
		if m == nil {
			continue
		}
		kw, arg := strings.ToLower(m[1]), strings.TrimSpace(m[2])
		switch kw {
		case "include":
			for _, pat := range strings.Fields(arg) {
				if !filepath.IsAbs(pat) {
					pat = filepath.Join(sshDir, pat)
				}
				matches, _ := filepath.Glob(pat)
				sort.Strings(matches)
				for _, p := range matches {
					s.scan(sshDir, p, depth+1)
				}
			}
		case "match":
			inMatch = true
			s.Matches = append(s.Matches, MatchBlock{Source: Source{File: path, Line: n}, Criteria: clean(arg, 300)})
		default:
			if inMatch {
				continue
			}
			s.Sources[kw] = append(s.Sources[kw], Source{File: path, Line: n})
		}
	}
}

// HardeningKeys are the keywords the hardening drop-in sets.
func (s *ConfigScan) HardeningKeys() []string {
	var out []string
	for k, src := range s.Sources {
		for _, x := range src {
			if filepath.Base(x.File) == HardeningDropIn {
				out = append(out, k)
				break
			}
		}
	}
	sort.Strings(out)
	return out
}

// Ports are the effective ports, as numbers.
func Ports(vals map[string][]string) []int {
	var out []int
	for _, v := range vals["port"] {
		if n, err := strconv.Atoi(v); err == nil && n > 0 && n < 65536 {
			out = append(out, n)
		}
	}
	sort.Ints(out)
	return out
}

// systemd reading --------------------------------------------------------

func unitProps(ctx context.Context, e *Env, unit string) map[string]string {
	out, err := e.Run(ctx, "systemctl", "show", "-p", "LoadState", "-p", "ActiveState", "-p", "UnitFileState", unit)
	props := map[string]string{}
	if err != nil {
		return props
	}
	for _, l := range strings.Split(out.Stdout, "\n") {
		if k, v, ok := strings.Cut(l, "="); ok {
			props[k] = strings.TrimSpace(v)
		}
	}
	return props
}

func loaded(p map[string]string) bool { return p["LoadState"] == "loaded" }

// FindUnit finds how sshd is run: the service (ssh on Debian and Ubuntu, sshd
// elsewhere) and an active socket unit (Ubuntu 22.10 and later).
func FindUnit(ctx context.Context, e *Env) Unit {
	var u Unit
	for _, n := range []string{"ssh", "sshd"} {
		p := unitProps(ctx, e, n+".service")
		if loaded(p) {
			u.Name, u.Active = n, p["ActiveState"] == "active"
			u.Enabled = strings.HasPrefix(p["UnitFileState"], "enabled")
			break
		}
	}
	for _, n := range []string{"ssh.socket", "sshd.socket"} {
		p := unitProps(ctx, e, n)
		if loaded(p) && p["ActiveState"] == "active" {
			u.Socket = n
			break
		}
	}
	return u
}

// OpenChange reads the keep-or-revert records without taking the lock (the
// same read rv_busy makes). It is nil when no change is open.
func OpenChange(e *Env) *Change {
	b, err := os.ReadFile(filepath.Join(e.ChangeDir, "current"))
	if err != nil {
		return nil
	}
	op := strings.TrimSpace(string(b))
	if op == "" || strings.Trim(op, "0123456789abcdefABCDEF-") != "" {
		return nil
	}
	st, err := os.ReadFile(filepath.Join(e.ChangeDir, op, "state")) //nolint:gosec // op is checked to be hex and dashes
	if err != nil {
		return nil
	}
	state := strings.TrimSpace(string(st))
	if state != "armed" && state != "reverting" && state != "arming" {
		return nil
	}
	c := &Change{OpID: op, State: state}
	//nolint:gosec // op is checked to be hex and dashes
	if m, err := os.ReadFile(filepath.Join(e.ChangeDir, op, "meta")); err == nil {
		for _, l := range strings.Split(string(m), "\n") {
			k, v, ok := strings.Cut(l, "=")
			if !ok {
				continue
			}
			switch k {
			case "module":
				c.Module = clean(v, 64)
			case "deadlineUtc", "deadline_utc":
				c.Deadline = clean(v, 64)
			}
		}
	}
	return c
}

// selinuxEnforcing reports whether SELinux is enforcing.
func selinuxEnforcing() bool {
	b, err := os.ReadFile("/sys/fs/selinux/enforce")
	return err == nil && strings.TrimSpace(string(b)) == "1"
}

var errNoSystemd = errors.New("no systemd")

// systemdPresent is true when systemd is PID 1.
func systemdPresent() error {
	if st, err := os.Stat("/run/systemd/system"); err != nil || !st.IsDir() {
		return errNoSystemd
	}
	return nil
}

// sshd is the path of sshd (Env.Sshd overrides the search, for tests).
func (e *Env) sshd() string {
	if e.Sshd != "" {
		return e.Sshd
	}
	return sshdBinary()
}

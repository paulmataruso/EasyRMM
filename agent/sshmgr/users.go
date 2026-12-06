package sshmgr

import (
	"bufio"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
)

// Account is one entry of the password database, with what decides whether
// somebody can sign in over SSH.
type Account struct {
	Name  string `json:"name"`
	UID   int    `json:"uid"`
	GID   int    `json:"gid"`
	Home  string `json:"home"`
	Shell string `json:"shell"`
	// Login: a person's account (root or UID_MIN and up) with a real shell.
	Login bool `json:"login"`
	// Admin: root, or a member of sudo, wheel or admin.
	Admin bool `json:"admin"`
	// Locked: the password is locked ("!" or "*"); keys still work.
	Locked  bool `json:"locked"`
	Expired bool `json:"expired"`
	// groups are all group names (primary first); not sent.
	groups []string
}

var adminGroups = map[string]bool{"sudo": true, "wheel": true, "admin": true}

var noLoginShells = map[string]bool{
	"/usr/sbin/nologin": true, "/sbin/nologin": true, "/bin/false": true, "/usr/bin/false": true,
	"/bin/sync": true, "/sbin/halt": true, "/sbin/shutdown": true, "/usr/sbin/nologin.real": true,
}

func uidMin(etc string) int {
	f, err := os.Open(filepath.Join(etc, "login.defs")) //nolint:gosec // a fixed file under etc
	if err != nil {
		return 1000
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		fs := strings.Fields(sc.Text())
		if len(fs) == 2 && fs[0] == "UID_MIN" {
			if n, err := strconv.Atoi(fs[1]); err == nil && n > 0 {
				return n
			}
		}
	}
	return 1000
}

// ReadAccounts reads passwd, shadow and group under etc. Accounts come back in
// UID order. A missing shadow file (not root, or a test) leaves Locked and
// Expired false.
func ReadAccounts(etc string, today int64) []Account {
	min := uidMin(etc)
	gnames := map[int]string{}
	members := map[string][]string{}                                // user -> group names
	if f, err := os.Open(filepath.Join(etc, "group")); err == nil { //nolint:gosec // a fixed file under etc
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			p := strings.Split(sc.Text(), ":")
			if len(p) < 4 {
				continue
			}
			if gid, err := strconv.Atoi(p[2]); err == nil {
				gnames[gid] = p[0]
			}
			for _, m := range strings.Split(p[3], ",") {
				if m != "" {
					members[m] = append(members[m], p[0])
				}
			}
		}
		_ = f.Close()
	}
	type shadow struct {
		locked, expired bool
	}
	sh := map[string]shadow{}
	if f, err := os.Open(filepath.Join(etc, "shadow")); err == nil { //nolint:gosec // a fixed file under etc
		sc := bufio.NewScanner(f)
		for sc.Scan() {
			p := strings.Split(sc.Text(), ":")
			if len(p) < 8 {
				continue
			}
			s := shadow{locked: strings.HasPrefix(p[1], "!") || strings.HasPrefix(p[1], "*")}
			if n, err := strconv.ParseInt(p[7], 10, 64); err == nil && n >= 0 && n <= today {
				s.expired = true
			}
			sh[p[0]] = s
		}
		_ = f.Close()
	}
	var out []Account
	f, err := os.Open(filepath.Join(etc, "passwd")) //nolint:gosec // a fixed file under etc
	if err != nil {
		return nil
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		p := strings.Split(sc.Text(), ":")
		if len(p) < 7 || strings.HasPrefix(p[0], "+") || strings.HasPrefix(p[0], "-") {
			continue
		}
		uid, e1 := strconv.Atoi(p[2])
		gid, e2 := strconv.Atoi(p[3])
		if e1 != nil || e2 != nil {
			continue
		}
		a := Account{Name: p[0], UID: uid, GID: gid, Home: p[5], Shell: p[6]}
		a.groups = append([]string{gnames[gid]}, members[p[0]]...)
		for _, g := range a.groups {
			if adminGroups[g] {
				a.Admin = true
			}
		}
		a.Admin = a.Admin || uid == 0
		shell := a.Shell
		if shell == "" {
			shell = "/bin/sh"
		}
		a.Login = (uid == 0 || (uid >= min && uid < 65534)) && !noLoginShells[shell] && filepath.IsAbs(a.Home)
		if s, ok := sh[a.Name]; ok {
			a.Locked, a.Expired = s.locked, s.expired
		}
		out = append(out, a)
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].UID < out[j].UID })
	return out
}

// find returns the named account.
func find(accts []Account, name string) (Account, bool) {
	for _, a := range accts {
		if a.Name == name {
			return a, true
		}
	}
	return Account{}, false
}

// globMatch is sshd's pattern: * and ?, and a leading ! to negate (in a list).
func globMatch(pat, s string) bool {
	if pat == "" {
		return s == ""
	}
	switch pat[0] {
	case '*':
		for i := 0; i <= len(s); i++ {
			if globMatch(pat[1:], s[i:]) {
				return true
			}
		}
		return false
	case '?':
		return s != "" && globMatch(pat[1:], s[1:])
	}
	return s != "" && pat[0] == s[0] && globMatch(pat[1:], s[1:])
}

// listMatches reports whether any of names matches the list, honoring "!".
// A negated match anywhere makes the whole list not match.
func listMatches(list []string, names ...string) bool {
	hit := false
	for _, pat := range list {
		neg := strings.HasPrefix(pat, "!")
		pat = strings.TrimPrefix(pat, "!")
		// user@host patterns: only the user part is known here.
		pat, _, _ = strings.Cut(pat, "@")
		for _, n := range names {
			if globMatch(pat, n) {
				if neg {
					return false
				}
				hit = true
			}
		}
	}
	return hit
}

func fields(vals map[string][]string, k string) []string {
	var out []string
	for _, v := range vals[k] {
		out = append(out, strings.Fields(v)...)
	}
	return out
}

// Allowed reports whether sshd's Allow/Deny lists and PermitRootLogin let the
// account sign in with a key at all. vals is `sshd -T` (for this user when
// Match blocks matter).
func Allowed(vals map[string][]string, a Account) bool {
	if a.UID == 0 {
		if v := vals["permitrootlogin"]; len(v) > 0 && v[0] == "no" {
			return false
		}
	}
	if l := fields(vals, "denyusers"); len(l) > 0 && listMatches(l, a.Name) {
		return false
	}
	if l := fields(vals, "denygroups"); len(l) > 0 && listMatches(l, a.groups...) {
		return false
	}
	if l := fields(vals, "allowusers"); len(l) > 0 && !listMatches(l, a.Name) {
		return false
	}
	if l := fields(vals, "allowgroups"); len(l) > 0 && !listMatches(l, a.groups...) {
		return false
	}
	return true
}

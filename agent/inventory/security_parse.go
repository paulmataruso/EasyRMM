package inventory

import (
	"slices"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// The pure parts of the security facts' collection on Linux (ADR-0082): they read the text of /etc/passwd,
// /etc/shadow and /etc/group. They are in a file of their own, with no build tag, so every platform tests them.

// sudoGroups are the groups whose members may become root on the systems that name them.
var sudoGroups = []string{"sudo", "wheel", "admin"}

type passwdEntry struct {
	name, uid, shell string
}

func parsePasswd(text string) []passwdEntry {
	var out []passwdEntry
	for _, line := range strings.Split(text, "\n") {
		f := strings.Split(strings.TrimSpace(line), ":")
		if len(f) < 7 || strings.HasPrefix(f[0], "#") || f[0] == "" || strings.HasPrefix(f[0], "+") || strings.HasPrefix(f[0], "-") {
			continue
		}
		out = append(out, passwdEntry{name: f[0], uid: f[2], shell: f[6]})
	}
	return out
}

// canLogIn says whether an account's shell lets someone sign in.
func canLogIn(shell string) bool {
	switch strings.TrimSpace(shell) {
	case "", "/usr/sbin/nologin", "/sbin/nologin", "/bin/false", "/usr/bin/false", "/bin/sync", "/sbin/halt", "/sbin/shutdown":
		return false
	}
	return true
}

// parseShadow reads the password field of each account. A locked account has a field that starts with "!" or "*".
func parseShadow(text string) map[string]string {
	out := map[string]string{}
	for _, line := range strings.Split(text, "\n") {
		f := strings.Split(strings.TrimSpace(line), ":")
		if len(f) < 2 || f[0] == "" {
			continue
		}
		out[f[0]] = f[1]
	}
	return out
}

// groupMembers lists the members of each group.
func groupMembers(text string) map[string][]string {
	out := map[string][]string{}
	for _, line := range strings.Split(text, "\n") {
		f := strings.Split(strings.TrimSpace(line), ":")
		if len(f) < 4 || f[0] == "" {
			continue
		}
		for _, m := range strings.Split(f[3], ",") {
			if m = strings.TrimSpace(m); m != "" {
				out[f[0]] = append(out[f[0]], m)
			}
		}
	}
	return out
}

// linuxAccounts reads the privileged and insecure accounts from the three files. shadow is empty when the agent could
// not read it, which leaves the insecure list empty (not read: the caller says so).
func linuxAccounts(passwd, shadow, group string) (priv []agentproto.PrivilegedAccount, insecure []agentproto.AccountIssue) {
	entries := parsePasswd(passwd)
	pw := parseShadow(shadow)
	shells := map[string]string{}
	for _, e := range entries {
		shells[e.name] = e.shell
		if e.uid == "0" && e.name != "root" {
			priv = append(priv, agentproto.PrivilegedAccount{Name: e.name, Why: agentproto.PrivilegedUID0, Enabled: canLogIn(e.shell) && !locked(pw, e.name)})
		}
		if field, ok := pw[e.name]; ok && field == "" && canLogIn(e.shell) {
			insecure = append(insecure, agentproto.AccountIssue{Name: e.name, Issue: agentproto.IssueNoPassword})
		}
	}
	seen := map[string]bool{}
	members := groupMembers(group)
	for _, g := range sudoGroups {
		for _, m := range members[g] {
			if seen[m] || m == "root" {
				continue
			}
			seen[m] = true
			priv = append(priv, agentproto.PrivilegedAccount{Name: m, Why: agentproto.PrivilegedSudo, Enabled: canLogIn(shells[m]) && !locked(pw, m)})
		}
	}
	sortAccounts(priv, insecure)
	return clipAccounts(priv), clipIssues(insecure)
}

// locked says an account's password field is a lock. An account with no entry in a shadow that could not be read is
// not called locked.
func locked(pw map[string]string, name string) bool {
	f, ok := pw[name]
	return ok && (strings.HasPrefix(f, "!") || strings.HasPrefix(f, "*"))
}

func sortAccounts(priv []agentproto.PrivilegedAccount, insecure []agentproto.AccountIssue) {
	slices.SortFunc(priv, func(a, b agentproto.PrivilegedAccount) int {
		if c := strings.Compare(a.Name, b.Name); c != 0 {
			return c
		}
		return strings.Compare(a.Why, b.Why)
	})
	slices.SortFunc(insecure, func(a, b agentproto.AccountIssue) int {
		if c := strings.Compare(a.Name, b.Name); c != 0 {
			return c
		}
		return strings.Compare(a.Issue, b.Issue)
	})
}

func clipAccounts(l []agentproto.PrivilegedAccount) []agentproto.PrivilegedAccount {
	if len(l) > agentproto.MaxSecurityAccounts {
		return l[:agentproto.MaxSecurityAccounts]
	}
	return l
}

func clipIssues(l []agentproto.AccountIssue) []agentproto.AccountIssue {
	if len(l) > agentproto.MaxSecurityAccounts {
		return l[:agentproto.MaxSecurityAccounts]
	}
	return l
}

// winUser is a local Windows account as the account API lists it.
type winUser struct {
	Name string
	// Flags are the UF_* bits of the account.
	Flags uint32
	// LastLogon is when the account last signed in on this computer; the zero time when never.
	LastLogon time.Time
}

// The account flags of USER_INFO_x (lmaccess.h).
const (
	ufAccountDisable   = 0x0002
	ufPasswdNotReqd    = 0x0020
	ufNormalAccount    = 0x0200
	ufDontExpirePasswd = 0x10000
)

// windowsAccounts reads the facts from the local accounts and the members of the local Administrators group (each
// "NAME" or "DOMAIN\\name", as the group lists it). computer is the computer's name, so a member of this computer is
// matched with its local account; a domain member or a group is taken as enabled, since the group does not say. now
// decides which accounts have been idle for agentproto.InactiveDays.
func windowsAccounts(users []winUser, admins []string, computer string, now time.Time) (priv []agentproto.PrivilegedAccount, insecure []agentproto.AccountIssue, inactive []string) {
	byName := map[string]winUser{}
	for _, u := range users {
		byName[strings.ToLower(u.Name)] = u
	}
	for _, a := range admins {
		domain, name, ok := strings.Cut(a, `\`)
		if !ok {
			domain, name = "", a
		}
		enabled := true
		if domain == "" || strings.EqualFold(domain, computer) {
			if u, found := byName[strings.ToLower(name)]; found {
				enabled = u.Flags&ufAccountDisable == 0
			}
		}
		priv = append(priv, agentproto.PrivilegedAccount{Name: a, Why: agentproto.PrivilegedAdministrators, Enabled: enabled})
	}
	cutoff := now.AddDate(0, 0, -agentproto.InactiveDays)
	for _, u := range users {
		if u.Flags&ufAccountDisable != 0 {
			continue
		}
		if u.Flags&ufPasswdNotReqd != 0 {
			insecure = append(insecure, agentproto.AccountIssue{Name: u.Name, Issue: agentproto.IssuePasswordNotRequired})
		}
		// An account that never signed in is not idle for a time; it is listed only when it has signed in and stopped.
		if !u.LastLogon.IsZero() && u.LastLogon.Before(cutoff) {
			inactive = append(inactive, u.Name)
		}
	}
	sortAccounts(priv, insecure)
	slices.Sort(inactive)
	if len(inactive) > agentproto.MaxSecurityAccounts {
		inactive = inactive[:agentproto.MaxSecurityAccounts]
	}
	return clipAccounts(priv), clipIssues(insecure), inactive
}

//go:build linux

package sshmgr

import (
	"context"
	"encoding/json"
	"os"
	"regexp"
	"strings"
)

func init() { Register("sessions", sessionsAction) }

// Session is one established SSH connection.
type Session struct {
	User      string `json:"user,omitempty"`
	Peer      string `json:"peer"`
	LocalPort int    `json:"localPort"`
	// Local is the address the connection came in on.
	Local string `json:"local,omitempty"`
}

var (
	ssProc = regexp.MustCompile(`\("([^"]+)",pid=(\d+)`)
)

// titleUser reads the user from a process title: "sshd: alice [priv]",
// "sshd: alice@pts/0", "sshd-session: alice [priv]".
func titleUser(t string) string {
	if !strings.HasPrefix(t, "sshd") {
		return ""
	}
	_, rest, ok := strings.Cut(t, ": ")
	if !ok {
		return ""
	}
	if i := strings.IndexAny(rest, " @"); i >= 0 {
		rest = rest[:i]
	}
	return clean(rest, 64)
}

// splitAddr splits "addr:port" or "[v6]:port".
func splitAddr(s string) (string, string) {
	i := strings.LastIndex(s, ":")
	if i < 0 {
		return s, ""
	}
	return strings.Trim(s[:i], "[]"), s[i+1:]
}

// parseSS reads `ss -H -tnp state established`. The user comes from the
// process title of the sshd that holds the connection ("sshd: alice [priv]").
func parseSS(out string, title func(pid string) string) []Session {
	seen := map[string]bool{}
	var res []Session
	for _, l := range strings.Split(out, "\n") {
		f := strings.Fields(l)
		if len(f) < 5 {
			continue
		}
		m := ssProc.FindStringSubmatch(strings.Join(f[4:], " "))
		if m == nil || m[1] != "sshd" {
			continue
		}
		laddr, lport := splitAddr(f[2])
		peer, _ := splitAddr(f[3])
		key := f[2] + ">" + f[3]
		if seen[key] {
			continue
		}
		seen[key] = true
		s := Session{Peer: clean(peer, 80), Local: clean(laddr, 80)}
		for _, c := range lport {
			if c < '0' || c > '9' {
				s.LocalPort = 0
				break
			}
			s.LocalPort = s.LocalPort*10 + int(c-'0')
		}
		if t := title(m[2]); t != "" {
			s.User = titleUser(t)
		}
		res = append(res, s)
	}
	return res
}

func procTitle(pid string) string {
	b, err := os.ReadFile("/proc/" + pid + "/cmdline") //nolint:gosec // pid is digits from ss
	if err != nil {
		return ""
	}
	return strings.TrimSpace(strings.ReplaceAll(string(b), "\x00", " "))
}

func sessionsAction(ctx context.Context, e *Env, raw json.RawMessage) (any, error) {
	var p struct {
		Action string `json:"action"`
	}
	if err := Decode(raw, &p); err != nil {
		return nil, err
	}
	out, err := e.Run(ctx, "ss", "-H", "-t", "-n", "-p", "state", "established")
	if err != nil {
		return nil, Fail("ss_failed", "The list of connections could not be read.")
	}
	list := parseSS(out.Stdout, procTitle)
	if list == nil {
		list = []Session{}
	}
	return sessionsAnswer{Sessions: list}, nil
}

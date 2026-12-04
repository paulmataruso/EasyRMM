package secedit

import (
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

// Scripts: startup and shutdown (computer), logon and logoff (user). Each is a list in scripts.ini (command scripts) and another in
// psscripts.ini (PowerShell), numbered from 0, and the files themselves sit in the GPO's own Scripts\<Kind> folder.

// ScriptKinds are the four kinds, with the side of the GPO each belongs to.
var ScriptKinds = []struct{ Kind, Side string }{
	{"Startup", "Machine"}, {"Shutdown", "Machine"}, {"Logon", "User"}, {"Logoff", "User"},
}

// ScriptEntry is one script in a list.
type ScriptEntry struct {
	Cmd    string `json:"cmd"`
	Params string `json:"params"`
}

// MaxScripts bounds a list; MaxScriptBody bounds a script file kept in the GPO.
const (
	MaxScripts    = 40
	MaxScriptBody = 48 << 10
)

var cmdRe = regexp.MustCompile(`^[A-Za-z0-9_. \\:$()-]{1,200}$`)

// SideOf says which side of the GPO a kind belongs to ("" for a kind that does not exist).
func SideOf(kind string) string {
	for _, k := range ScriptKinds {
		if k.Kind == kind {
			return k.Side
		}
	}
	return ""
}

// InGPO says whether a command names a file kept in the GPO's own script folder (no folder in it).
func InGPO(cmd string) bool { return !strings.ContainsAny(cmd, `\:`) }

// CheckEntry says why a script entry is not allowed, or "".
func CheckEntry(e ScriptEntry) string {
	switch {
	case !cmdRe.MatchString(e.Cmd) || strings.Contains(e.Cmd, ".."):
		return "A script's name is a file name or a path, without .. and without special characters."
	case len(e.Params) > 500 || strings.ContainsAny(e.Params, "\r\n\x00"):
		return "The parameters are at most 500 characters on one line."
	}
	return ""
}

// ScriptList reads the entries of one kind from a scripts.ini or psscripts.ini.
func (f *INF) ScriptList(kind string) []ScriptEntry {
	out := []ScriptEntry{}
	for i := 0; i < 1000; i++ {
		cmd, ok := f.Get(kind, strconv.Itoa(i)+"CmdLine")
		if !ok {
			break
		}
		params, _ := f.Get(kind, strconv.Itoa(i)+"Parameters")
		out = append(out, ScriptEntry{Cmd: cmd, Params: params})
	}
	return out
}

// SetScriptList replaces the entries of one kind, numbered from 0 in the order given. Other lines of the section are kept.
func (f *INF) SetScriptList(kind string, entries []ScriptEntry) error {
	if SideOf(kind) == "" {
		return fmt.Errorf("a script is a Startup, Shutdown, Logon or Logoff script")
	}
	if len(entries) > MaxScripts {
		return fmt.Errorf("at most %d scripts", MaxScripts)
	}
	for _, e := range entries {
		if msg := CheckEntry(e); msg != "" {
			return fmt.Errorf("%s", msg)
		}
	}
	if s := f.section(kind, false); s != nil {
		kept := s.Lines[:0]
		for _, l := range s.Lines {
			if l.KV && isScriptKey(l.Key) {
				continue
			}
			kept = append(kept, l)
		}
		s.Lines = kept
	}
	s := f.section(kind, true)
	for i, e := range entries {
		s.Lines = append(s.Lines, kv(strconv.Itoa(i)+"CmdLine", e.Cmd), kv(strconv.Itoa(i)+"Parameters", e.Params))
	}
	f.dropEmpty(s)
	return nil
}

var scriptKeyRe = regexp.MustCompile(`^\d+(CmdLine|Parameters)$`)

func isScriptKey(k string) bool { return scriptKeyRe.MatchString(k) }

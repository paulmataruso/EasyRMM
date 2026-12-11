package logcollect

import (
	"context"
	"errors"
	"os"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// goos is the operating system the collector runs on.
var goos = runtime.GOOS

// SourceOn says whether a source is read under the policy: the organization's
// setting where it has one, else the source's own default (the catalog's
// access logs and Docker containers are off by default).
func (p *Policy) SourceOn(source string, byDefault bool) bool {
	if t, ok := p.tuning(source); ok && t.Enabled != nil {
		return *t.Enabled
	}
	return byDefault
}

// AppSet makes the readers of the catalog's applications that the agent found
// (apps.json), reusing a reader for as long as its application is there, so
// that what a reader remembers (the column names of a W3C file) is kept.
type AppSet struct {
	// Spool is the collector's spool, where apps.json is.
	Spool string
	// Socket is the agent's socket that passes the files of a source
	// (Linux); empty reads files by path, which Windows does.
	Socket string
	// OS is the operating system, default the running one.
	OS string

	mu    sync.Mutex
	cache map[string]Reader
}

func (s *AppSet) os() string {
	if s.OS != "" {
		return s.OS
	}
	return goos
}

// Readers returns the readers of what was found and the policy allows.
func (s *AppSet) Readers(p *Policy) []Reader {
	if s == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.cache == nil {
		s.cache = map[string]Reader{}
	}
	var out []Reader
	live := map[string]bool{}
	for _, f := range ReadApps(s.Spool).Found {
		a, ok := AppFor(f.Source)
		if !ok || a.OS != s.os() || !p.SourceOn(a.Source, !a.OptIn) {
			continue
		}
		for _, r := range s.readersOf(a, f) {
			live[r.Name()] = true
			if c, ok := s.cache[r.Name()]; ok {
				r = c
			} else {
				s.cache[r.Name()] = r
			}
			out = append(out, r)
		}
	}
	for name := range s.cache {
		if !live[name] {
			delete(s.cache, name)
		}
	}
	return out
}

func (s *AppSet) readersOf(a App, f Found) []Reader {
	var rs []Reader
	// An application found installed shows in the console whether or not it
	// logs anything the filter keeps (a service that writes only at info).
	if len(f.Units) > 0 || f.Files || len(f.Channels) > 0 {
		rs = append(rs, &presence{app: a})
	}
	if a.OS == "linux" {
		for _, u := range f.Units {
			rs = append(rs, &Journal{Match: Match{Unit: u}, Custom: a.Source, Suffix: u})
		}
	}
	if a.OS == "windows" {
		for _, ch := range f.Channels {
			rs = append(rs, NewWindowsChannel(Channel{Name: ch, Source: a.Source}))
		}
	}
	if f.Files && a.Format != "" {
		if parse := ParserFor(a.Format); parse != nil {
			source := a.Source
			rs = append(rs, &Audit{Close: true, Label: "app:" + source, Files: s.files(a),
				Parse: func(line string) (logblock.Event, bool) {
					e, ok := parse(line)
					e.Source = source
					return e, ok
				}})
		}
	}
	return rs
}

// files returns where an application's files come from: descriptors the agent
// passes (Linux, where the logs are root's), or the files themselves.
func (s *AppSet) files(a App) func() ([]*os.File, error) {
	if s.Socket != "" && a.OS == "linux" {
		sock, source := s.Socket, a.Source
		return func() ([]*os.File, error) { return FetchApp(sock, source) }
	}
	return func() ([]*os.File, error) {
		var out []*os.File
		for _, p := range AppFilePaths(a.Files, maxAppFiles) {
			if f, err := os.Open(p); err == nil { //nolint:gosec // a path the catalog's patterns matched
				out = append(out, f)
			}
		}
		if len(out) == 0 {
			return nil, errors.New("no log file to read")
		}
		return out, nil
	}
}

// PresenceID is the ID of the one event that says an application was found.
const PresenceID = "detected"

// presence emits one event, the first time it is read, that says the
// application is installed on the computer. It makes the application appear
// in the console whatever its log volume or levels: detection rests on the
// unit, file or channel being there (ADR-0114), not on the filter keeping a
// line. The collector's cursor remembers that it was said.
type presence struct{ app App }

func (p *presence) Name() string { return "present:" + p.app.Source }

func (p *presence) Read(_ context.Context, cursor string, _ time.Time, _ int) ([]logblock.Event, string, error) {
	if cursor != "" {
		return nil, cursor, nil
	}
	return []logblock.Event{{
		Time: time.Now().UTC(), Source: p.app.Source, ID: PresenceID, Level: "info",
		Message: p.app.Label + " was found installed on this computer",
		Fields:  map[string]string{"presence": "1"},
	}}, "1", nil
}

// Follow (live view). While someone watches a device's logs in the console the
// agent has the collector read, and the uploader send, every two seconds
// instead of every thirty and sixty. It tells the collector through a file in
// the spool, as it does the source settings; the file holds the end of the
// lease in Unix seconds, and the collector ignores one that is further off than
// the longest the agent follows.
const (
	FollowFile = "follow"
	// FollowEvery is how often the collector reads while following.
	FollowEvery = agentproto.LogFollowEvery
)

// WriteFollow records that the collector is to follow until t; a zero t ends it.
func WriteFollow(spoolDir string, t time.Time) error {
	path := spoolDir + string(os.PathSeparator) + FollowFile
	if t.IsZero() {
		if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		return nil
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, []byte(strconv.FormatInt(t.Unix(), 10)), 0o644); err != nil { //nolint:gosec // read by the collector's own user; holds no secret
		return err
	}
	return os.Rename(tmp, path)
}

// Following says whether the spool's follow lease is in force at now.
func Following(spoolDir string, now time.Time) bool {
	b, err := os.ReadFile(spoolDir + string(os.PathSeparator) + FollowFile) //nolint:gosec // a fixed name in the spool
	if err != nil {
		return false
	}
	n, err := strconv.ParseInt(strings.TrimSpace(string(b)), 10, 64)
	if err != nil {
		return false
	}
	until := time.Unix(n, 0)
	return until.After(now) && until.Before(now.Add(agentproto.MaxFollow+time.Minute))
}

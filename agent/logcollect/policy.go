package logcollect

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// SourcesFile is the organization's source settings (agentproto.LogSources)
// in the spool, which the agent writes from the signed `logs.sources` setting
// and the collector reads before every pass. The collector never opens the
// agent's state, so this is how settings reach it; it checks the file with
// the same function the server and the agent do and keeps the defaults for
// one that is damaged.
const SourcesFile = "sources.json"

// Policy is the source settings in effect: the defaults of DefaultFilters,
// tuned. A nil Policy is the defaults alone.
type Policy struct {
	cfg    agentproto.LogSources
	custom map[string]agentproto.CustomLogSource
}

// NewPolicy builds a policy from a checked document.
func NewPolicy(cfg agentproto.LogSources) *Policy {
	p := &Policy{cfg: cfg, custom: map[string]agentproto.CustomLogSource{}}
	for _, c := range cfg.Custom {
		p.custom[c.Name] = c
	}
	return p
}

// LoadPolicy reads the spool's sources file. A missing file is the defaults
// (nil, nil); a damaged one is an error and the caller keeps the defaults.
func LoadPolicy(spoolDir string) (*Policy, error) {
	b, err := os.ReadFile(filepath.Join(spoolDir, SourcesFile)) //nolint:gosec // a fixed file name in the spool folder
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	cfg, err := agentproto.ParseLogSources(json.RawMessage(b))
	if err != nil {
		return nil, err
	}
	return NewPolicy(cfg), nil
}

// WritePolicy makes the spool's sources file say raw (a checked document), or
// removes it when raw is nil: the defaults. It writes nothing when the file
// already holds it, and reports whether it changed the file.
func WritePolicy(spoolDir string, raw json.RawMessage) (bool, error) {
	path := filepath.Join(spoolDir, SourcesFile)
	old, rerr := os.ReadFile(path) //nolint:gosec // a fixed file name in the spool folder
	if raw == nil {
		if errors.Is(rerr, os.ErrNotExist) {
			return false, nil
		}
		return true, os.Remove(path)
	}
	if rerr == nil && string(old) == string(raw) {
		return false, nil
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, raw, 0o644); err != nil { //nolint:gosec // read by the collector's own user; holds no secret
		return false, err
	}
	return true, os.Rename(tmp, path)
}

// Priority says whether a source is a priority source under the policy: the
// organization's tuning decides where it says, else the built-in default. A
// priority source's blocks are sealed first and dropped last when the spool is
// full.
func (p *Policy) Priority(source string) bool {
	if t, ok := p.tuning(source); ok && t.Priority != nil {
		return *t.Priority
	}
	return DefaultPriority(source)
}

func (p *Policy) tuning(source string) (agentproto.LogSourceTuning, bool) {
	if p == nil {
		return agentproto.LogSourceTuning{}, false
	}
	if c, ok := p.custom[source]; ok {
		return c.LogSourceTuning, true
	}
	t, ok := p.cfg.Sources[source]
	return t, ok
}

// Keep says whether an event is kept under the policy: the source's default
// filter, a custom source keeping everything its filter does not narrow, then
// the organization's tuning. A source turned off keeps nothing; a code on the
// exclude list is dropped; one on the include list is kept; a lowest level
// drops what is below it.
func (p *Policy) Keep(e logblock.Event) bool {
	if p == nil {
		return KeepEvent(e)
	}
	t, tuned := p.tuning(e.Source)
	if tuned && t.Enabled != nil && !*t.Enabled {
		return false
	}
	for _, c := range t.Exclude {
		if c == e.ID {
			return false
		}
	}
	if _, custom := p.custom[e.Source]; custom {
		return p.keepCustom(e, t)
	}
	for _, c := range t.Include {
		if c == e.ID {
			return true
		}
	}
	// A lowest level adds to what the default keeps, as a source's own does.
	return KeepEvent(e) || (t.MinLevel != "" && levelRank(e.Level) >= levelRank(t.MinLevel))
}

// keepCustom keeps a custom source's events: those with an included code, or
// of the lowest level or worse, or all where neither is given.
func (p *Policy) keepCustom(e logblock.Event, t agentproto.LogSourceTuning) bool {
	if len(t.Include) == 0 && t.MinLevel == "" {
		return true
	}
	for _, c := range t.Include {
		if c == e.ID {
			return true
		}
	}
	return t.MinLevel != "" && levelRank(e.Level) >= levelRank(t.MinLevel)
}

// Treat applies what a source's settings say about fields: a custom source's
// own sensitive field names move to the sensitive part (a custom source can
// mark more fields, never fewer), and a custom source's rendered message,
// which may repeat them, is dropped when it marks any.
func (p *Policy) Treat(e logblock.Event) logblock.Event {
	if p == nil {
		return e
	}
	c, ok := p.custom[e.Source]
	if !ok || len(c.SensitiveFields) == 0 {
		return e
	}
	moved := false
	for _, name := range c.SensitiveFields {
		if v, ok := e.Fields[name]; ok {
			if e.Sensitive == nil {
				e.Sensitive = map[string]string{}
			}
			e.Sensitive[name] = v
			delete(e.Fields, name)
			moved = true
		}
	}
	if moved {
		e.Message = ""
	}
	return e
}

// Readers are the readers of the custom sources that fit this computer: a
// Windows channel on Windows, a unit or identifier on Linux.
func (p *Policy) Readers() []Reader {
	if p == nil {
		return nil
	}
	var rs []Reader
	for _, c := range p.cfg.Custom {
		switch {
		case c.Channel != "" && runtime.GOOS == "windows":
			rs = append(rs, ReaderFor(Channel{Name: c.Channel, Source: c.Name}))
		case c.Channel == "" && runtime.GOOS != "windows":
			rs = append(rs, &Journal{Match: Match{Unit: c.Unit, Identifier: c.Identifier}, Custom: c.Name})
		}
	}
	return rs
}

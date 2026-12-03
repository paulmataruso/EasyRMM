// Package logconfig is "Configure logging" (ADR-0060, slice 4): it sets the
// computer's own logging so that the events worth collecting are written, and
// puts back what it changed.
//
// It runs in the agent, never in the collector. Every change is recorded
// before it is made (the value before and the value set) in logging.json, and
// undone only where the computer still has the value this package set.
// Values are only ever raised. A value that someone else owns (Group Policy,
// MDM) is never written.
package logconfig

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// StateFile is the record of what was changed, in the agent's state folder.
const StateFile = "logging.json"

// Item statuses, as the console shows them.
const (
	StatusSet     = "set"               // changed by this feature
	StatusInPlace = "in place"          // already as strict as the table
	StatusManaged = "managed elsewhere" // an owner holds it; never written
	StatusCheck   = "check only"        // the owner cannot be told; never written
	StatusSkipped = "skipped"           // does not apply here
	StatusFailed  = "failed"
	StatusRemoved = "put back"
	StatusLeft    = "left"
)

// Item is the outcome for one setting.
type Item struct {
	ID     string `json:"id"`
	Status string `json:"status"`
	Detail string `json:"detail,omitempty"`
}

// Report is what one run did, in the order it did it.
type Report struct {
	Items []Item `json:"items"`
}

func (r *Report) add(id, status, detail string) {
	r.Items = append(r.Items, Item{ID: id, Status: status, Detail: detail})
}

// AuditChanges lists, for the server, the changes of a run that make the
// computer write audit-policy events (Windows 4719, auditd's CONFIG_CHANGE), so
// that the server tells them from someone else's (ADR-0060, Detections). Each
// kind is named at the run's start and at its end, since the events fall in
// between. A change is a status of set or put back; a registry value or the
// journal writes no such event. It carries no setting values.
func (r Report) AuditChanges(windows bool, start, end time.Time) []agentproto.CollectedChange {
	kinds := map[string]string{}
	for _, i := range r.Items {
		if i.Status != StatusSet && i.Status != StatusRemoved {
			continue
		}
		switch {
		case windows && isSubcategory(i.ID):
			kinds[agentproto.ChangeAuditPolicy] = "an audit subcategory"
		case !windows && (i.ID == idRules || i.ID == idBacklog || i.ID == "auditd"):
			kinds[agentproto.ChangeAuditRules] = "the audit rules"
		}
	}
	var out []agentproto.CollectedChange
	for _, kind := range []string{agentproto.ChangeAuditPolicy, agentproto.ChangeAuditRules} {
		if detail, ok := kinds[kind]; ok {
			out = append(out,
				agentproto.CollectedChange{Time: start.UTC(), Kind: kind, Detail: detail},
				agentproto.CollectedChange{Time: end.UTC(), Kind: kind, Detail: detail})
		}
	}
	return out
}

func isSubcategory(id string) bool {
	for _, sc := range AuditTable {
		if id == "audit."+sc.Name {
			return true
		}
	}
	return false
}

// Failed lists the items that failed.
func (r Report) Failed() []Item {
	var out []Item
	for _, i := range r.Items {
		if i.Status == StatusFailed {
			out = append(out, i)
		}
	}
	return out
}

// Change is one recorded change: what kind, where, the value before (empty
// with Absent when there was none) and the value set.
type Change struct {
	ID     string `json:"id"`
	Target string `json:"target"`
	Before string `json:"before"`
	Absent bool   `json:"absent,omitempty"`
	Set    string `json:"set"`
}

// Record is logging.json.
type Record struct {
	Changes []Change `json:"changes"`
}

func (r *Record) find(id string) *Change {
	for i := range r.Changes {
		if r.Changes[i].ID == id {
			return &r.Changes[i]
		}
	}
	return nil
}

// put records a change, keeping the oldest "before" for an id already there:
// raising a value twice must still put back the first value.
func (r *Record) put(c Change) {
	if old := r.find(c.ID); old != nil {
		old.Set = c.Set
		return
	}
	r.Changes = append(r.Changes, c)
}

func (r *Record) drop(id string) {
	out := r.Changes[:0]
	for _, c := range r.Changes {
		if c.ID != id {
			out = append(out, c)
		}
	}
	r.Changes = out
}

// Runner starts a program and returns its combined output. Tests replace it.
type Runner func(ctx context.Context, name string, args ...string) (string, error)

// SystemRunner runs the real program.
func SystemRunner(ctx context.Context, name string, args ...string) (string, error) {
	out, err := exec.CommandContext(ctx, name, args...).CombinedOutput() //nolint:gosec // fixed programs with arguments built here
	return string(out), err
}

// Settings are the switches that reach the agent (logs.* keys).
type Settings struct {
	CommandLines      bool
	DomainControllers bool
}

// Store keeps logging.json; one per agent.
type Store struct {
	Path string
	mu   sync.Mutex
}

// NewStore is the record in dir.
func NewStore(dir string) *Store { return &Store{Path: filepath.Join(dir, StateFile)} }

// Load reads the record; a missing or damaged file is an empty record.
func (s *Store) Load() Record {
	var r Record
	b, err := os.ReadFile(s.Path)
	if err != nil || json.Unmarshal(b, &r) != nil {
		return Record{}
	}
	return r
}

// Save writes the record atomically, or removes the file when it is empty.
func (s *Store) Save(r Record) error {
	if len(r.Changes) == 0 {
		if err := os.Remove(s.Path); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		return nil
	}
	b, err := json.MarshalIndent(r, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(s.Path), 0o700); err != nil {
		return err
	}
	tmp := s.Path + ".tmp"
	if err := os.WriteFile(tmp, b, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, s.Path)
}

func trim(s string) string { return strings.TrimSpace(s) }

func firstLine(s string) string {
	s = trim(s)
	if i := strings.IndexByte(s, '\n'); i >= 0 {
		s = s[:i]
	}
	return s
}

func errText(out string, err error) string {
	if l := firstLine(out); l != "" {
		return l
	}
	return fmt.Sprint(err)
}

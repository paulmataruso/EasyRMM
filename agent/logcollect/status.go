package logcollect

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/logblock"
)

// StatusFile is the collector's account of itself in the spool (ADR-0060,
// Status). The collector writes it after every pass; the agent, which can talk
// to the server, reads it. It holds no event text.
const StatusFile = "status.json"

// Status is what the collector knows of its own work since it started.
type Status struct {
	At      time.Time                 `json:"at"`
	Sources []agentproto.SourceStatus `json:"sources"`
	Readers []agentproto.ReaderStatus `json:"readers"`
	Dropped int64                     `json:"dropped"`
}

// stats is kept by the collector between passes.
type stats struct {
	sources map[string]*agentproto.SourceStatus
	readers map[string]*agentproto.ReaderStatus
	dropped int64
}

func newStats() *stats {
	return &stats{sources: map[string]*agentproto.SourceStatus{}, readers: map[string]*agentproto.ReaderStatus{}}
}

// sealed notes a block written: the source's newest event, how late it was
// written (its delay) and how many events the source has had.
func (s *stats) sealed(b *logblock.Sealed, now time.Time) {
	st := s.sources[b.Source]
	if st == nil {
		st = &agentproto.SourceStatus{Source: b.Source}
		s.sources[b.Source] = st
	}
	if b.End.After(st.LastEvent) {
		st.LastEvent = b.End.UTC()
	}
	st.DelaySeconds = max(0, int(now.Sub(b.End).Seconds()))
	st.Events += int64(b.Count)
}

// failed notes a reader that could not read: a stretch the collector did not
// see, which it reads again from its position at the next pass.
func (s *stats) failed(reader string) {
	r := s.readers[reader]
	if r == nil {
		r = &agentproto.ReaderStatus{Reader: reader}
		s.readers[reader] = r
	}
	r.Failures++
}

// snapshot is the status to write, in a fixed order and within the bounds a
// report has.
func (s *stats) snapshot(now time.Time) Status {
	st := Status{At: now.UTC(), Dropped: s.dropped, Sources: []agentproto.SourceStatus{}, Readers: []agentproto.ReaderStatus{}}
	for _, v := range s.sources {
		st.Sources = append(st.Sources, *v)
	}
	sort.Slice(st.Sources, func(i, j int) bool { return st.Sources[i].Source < st.Sources[j].Source })
	for _, v := range s.readers {
		st.Readers = append(st.Readers, *v)
	}
	sort.Slice(st.Readers, func(i, j int) bool { return st.Readers[i].Reader < st.Readers[j].Reader })
	if len(st.Sources) > agentproto.MaxStatusItems {
		st.Sources = st.Sources[:agentproto.MaxStatusItems]
	}
	if len(st.Readers) > agentproto.MaxStatusItems {
		st.Readers = st.Readers[:agentproto.MaxStatusItems]
	}
	return st
}

// WriteStatus writes the status into the spool.
func (s *Spool) WriteStatus(st Status) error {
	b, err := json.Marshal(st)
	if err != nil {
		return err
	}
	return writeAtomic(filepath.Join(s.Dir, StatusFile), b)
}

// ReadStatus reads the collector's status from a spool; ok is false when there
// is none or it is not valid.
func ReadStatus(dir string) (Status, bool) {
	var st Status
	b, err := os.ReadFile(filepath.Join(dir, StatusFile)) //nolint:gosec // the agent's own spool
	if err != nil || json.Unmarshal(b, &st) != nil {
		return Status{}, false
	}
	return st, true
}

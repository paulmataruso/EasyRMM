package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/agent/logcollect"
	"github.com/paulmataruso/easyrmm/agent/logconfig"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// What the agent tells the server of logging on the computer (ADR-0060,
// Status): the last run of Configure logging, item by item, and on Linux the
// state of the authentication log's file source. It is sent when it changes and
// at least hourly, in a request of the collected logs' route with no blocks.

const (
	statusEvery  = time.Minute
	statusRepeat = time.Hour
	// statusRetry is how long a failed send waits: a server that does not know
	// the status is not asked every minute.
	statusRetry = 10 * time.Minute
)

// logStatus holds the two parts and when the last one was sent. The zero value
// is ready.
type logStatus struct {
	mu         sync.Mutex
	configure  *agentproto.ConfigureStatus
	file       *agentproto.FileSourceStatus
	collection *agentproto.CollectionStatus
	collector  *logcollect.Status
	sentSig    string
	sentAt     time.Time
	// retryAt is when a send that failed may be tried again.
	retryAt time.Time
}

// statusDetail bounds a text the way the server will.
func statusDetail(s string) string {
	if len(s) > agentproto.MaxStatusDetail {
		return s[:agentproto.MaxStatusDetail]
	}
	return s
}

// setConfigure records a run of Configure logging.
func (s *logStatus) setConfigure(on bool, rep logconfig.Report, at time.Time) {
	st := &agentproto.ConfigureStatus{Mode: agentproto.ConfigureConfigured, At: at.UTC()}
	if !on {
		st.Mode = agentproto.ConfigureUndone
	}
	for _, i := range rep.Items {
		if len(st.Items) == agentproto.MaxStatusItems {
			break
		}
		st.Items = append(st.Items, agentproto.ConfigureItem{ID: statusDetail(i.ID), Status: statusDetail(i.Status), Detail: statusDetail(i.Detail)})
	}
	s.mu.Lock()
	s.configure = st
	s.mu.Unlock()
}

// setFile records the state of the authentication log's file source; nil
// where there is none (collection is off, or the computer is not Linux).
func (s *logStatus) setFile(f *agentproto.FileSourceStatus) {
	s.mu.Lock()
	s.file = f
	s.mu.Unlock()
}

// setCollection records why collection that is on collects nothing; nil
// where it can run or is off.
func (s *logStatus) setCollection(c *agentproto.CollectionStatus) {
	s.mu.Lock()
	s.collection = c
	s.mu.Unlock()
}

// collectionStatus says why collection that is on collects nothing, and
// only then: the computer's system has no collector (neither Linux nor
// Windows), or the collector could not be installed (failure is the reason).
// A running collector, or collection that is off or not set, says nothing.
func collectionStatus(goos string, held, on, running bool, failure string) *agentproto.CollectionStatus {
	if !held || !on || running {
		return nil
	}
	switch {
	case goos != "linux" && goos != "windows":
		return &agentproto.CollectionStatus{State: agentproto.CollectionUnavailable, Detail: "Log collection is on, but the agent has no log collector for this kind of computer."}
	case failure != "":
		return &agentproto.CollectionStatus{State: agentproto.CollectionUnavailable, Detail: statusDetail("Log collection is on, but the log collector could not be installed on this computer: " + failure)}
	}
	return nil
}

// setCollector records the collector's own account; nil where there is none.
func (s *logStatus) setCollector(c *logcollect.Status) {
	s.mu.Lock()
	s.collector = c
	s.mu.Unlock()
}

// due returns the status to send now, or nil: when it differs from what was
// last sent, or the last one is an hour old.
func (s *logStatus) due(now time.Time) (*agentproto.CollectedStatus, string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.configure == nil && s.file == nil && s.collection == nil && s.collector == nil {
		return nil, ""
	}
	st := &agentproto.CollectedStatus{Configure: s.configure, File: s.file, Collection: s.collection}
	// What decides a send: the collector's counters and times change at every
	// pass, so only the sources present, the delays to the quarter hour, the
	// reader failures and the drops are compared; the numbers go with the next
	// send.
	stable := *st
	if c := s.collector; c != nil {
		st.Sources, st.Readers, st.Dropped = c.Sources, c.Readers, c.Dropped
		stable.Readers, stable.Dropped = c.Readers, c.Dropped
		for _, v := range c.Sources {
			stable.Sources = append(stable.Sources, agentproto.SourceStatus{Source: v.Source, DelaySeconds: v.DelaySeconds / 900 * 900})
		}
	}
	raw, err := json.Marshal(&stable)
	if err != nil {
		return nil, ""
	}
	sig := string(raw)
	if sig == s.sentSig && now.Sub(s.sentAt) < statusRepeat {
		return nil, ""
	}
	if now.Before(s.retryAt) {
		return nil, ""
	}
	return st, sig
}

// sent records the outcome of a send.
func (s *logStatus) sent(sig string, ok bool, now time.Time) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if ok {
		s.sentSig, s.sentAt, s.retryAt = sig, now, time.Time{}
	} else {
		s.retryAt = now.Add(statusRetry)
	}
}

// fileSourceStatus tells where the authentication log's file source stands on
// this computer (Linux).
func fileSourceStatus(journalKeepsNothing bool, haveFile func() bool) *agentproto.FileSourceStatus {
	switch {
	case !journalKeepsNothing:
		return &agentproto.FileSourceStatus{State: agentproto.FileNotNeeded, Detail: "The journal keeps the messages, so the file would store them twice."}
	case haveFile():
		return &agentproto.FileSourceStatus{State: agentproto.FileReading, Detail: "The journal keeps nothing, so the authentication log's file is read."}
	default:
		return &agentproto.FileSourceStatus{State: agentproto.FileMissing, Detail: "The journal keeps nothing and there is no authentication log file to read."}
	}
}

// runStatus sends the status while ctx lives.
func (e *env) runStatus(ctx context.Context, c *client.Client) {
	for {
		now := time.Now()
		if st, sig := e.logStatus.due(now); st != nil {
			_, err := c.CollectedLogs(ctx, agentproto.CollectedBatch{Status: st})
			var ce *client.Error
			// A server that does not take collected logs, or whose store is down,
			// is asked again later.
			ok := err == nil
			if errors.As(err, &ce) && ce.Status == http.StatusNotFound {
				ok = true
			}
			e.logStatus.sent(sig, ok, now)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(statusEvery):
		}
	}
}

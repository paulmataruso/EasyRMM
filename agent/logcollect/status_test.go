package logcollect

import (
	"context"
	"errors"
	"testing"
)

// The collector writes its own account into the spool, and the agent reads it
// (ADR-0060, Status): the sources it saw, how late, and the passes a reader failed.
func TestCollectorWritesItsStatusIntoTheSpool(t *testing.T) {
	sp := newSpool(t)
	good := &fakeReader{name: "good", events: events(3, "custom.source")}
	bad := &fakeReader{name: "bad", err: errors.New("boom")}
	c := &Collector{Readers: []Reader{bad, good}, Spool: sp}
	c.Pass(context.Background())
	c.Pass(context.Background())
	st, ok := ReadStatus(sp.Dir)
	if !ok {
		t.Fatal("no status was written")
	}
	if len(st.Sources) != 1 || st.Sources[0].Source != "custom.source" || st.Sources[0].Events != 3 || st.Sources[0].LastEvent.IsZero() {
		t.Fatalf("sources %+v", st.Sources)
	}
	if len(st.Readers) != 1 || st.Readers[0].Reader != "bad" || st.Readers[0].Failures != 2 {
		t.Fatalf("readers %+v", st.Readers)
	}
}

func TestStatusCountsWhatTheSpoolDropped(t *testing.T) {
	sp := newSpool(t)
	sp.MaxBytes = 1
	c := &Collector{Readers: []Reader{&fakeReader{name: "j", events: events(5, "custom.source")}}, Spool: sp, BatchEvents: 1}
	c.Pass(context.Background())
	if st, _ := ReadStatus(sp.Dir); st.Dropped == 0 {
		t.Fatalf("drops not counted: %+v", st)
	}
}

func TestReadStatusOfNothing(t *testing.T) {
	if _, ok := ReadStatus(t.TempDir()); ok {
		t.Fatal("a status from an empty spool")
	}
}

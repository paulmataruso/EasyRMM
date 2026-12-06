package main

import (
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/logconfig"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestLogStatusIsSentWhenItChangesAndHourly(t *testing.T) {
	var s logStatus
	now := time.Date(2026, 12, 4, 10, 0, 0, 0, time.UTC)
	if st, _ := s.due(now); st != nil {
		t.Fatal("a status with nothing known is sent")
	}
	s.setConfigure(true, logconfig.Report{Items: []logconfig.Item{{ID: "audit.logon", Status: logconfig.StatusSet}, {ID: "audit.x", Status: logconfig.StatusManaged, Detail: "Group Policy"}}}, now)
	st, sig := s.due(now)
	if st == nil || st.Configure == nil || st.Configure.Mode != agentproto.ConfigureConfigured || len(st.Configure.Items) != 2 {
		t.Fatalf("%+v", st)
	}
	s.sent(sig, true, now)
	if st, _ := s.due(now.Add(30 * time.Minute)); st != nil {
		t.Fatal("sent again within the hour with nothing changed")
	}
	if st, _ := s.due(now.Add(61 * time.Minute)); st == nil {
		t.Fatal("not sent after an hour")
	}
	// A change is sent at once.
	s.setFile(&agentproto.FileSourceStatus{State: agentproto.FileMissing})
	st, sig = s.due(now.Add(time.Minute))
	if st == nil || st.File == nil {
		t.Fatal("a changed status was held back")
	}
	// A failed send waits, then tries again.
	s.sent(sig, false, now.Add(time.Minute))
	if st, _ := s.due(now.Add(5 * time.Minute)); st != nil {
		t.Fatal("a failed send was tried again at once")
	}
	if st, _ := s.due(now.Add(12 * time.Minute)); st == nil {
		t.Fatal("a failed send was never tried again")
	}
}

func TestLogStatusBoundsWhatItSends(t *testing.T) {
	var s logStatus
	var items []logconfig.Item
	for range agentproto.MaxStatusItems + 10 {
		items = append(items, logconfig.Item{ID: "x", Status: "set", Detail: strings.Repeat("a", 1000)})
	}
	s.setConfigure(false, logconfig.Report{Items: items}, time.Now())
	st, _ := s.due(time.Now())
	if st.Configure.Mode != agentproto.ConfigureUndone || len(st.Configure.Items) != agentproto.MaxStatusItems || len(st.Configure.Items[0].Detail) != agentproto.MaxStatusDetail {
		t.Fatalf("%d items, detail %d", len(st.Configure.Items), len(st.Configure.Items[0].Detail))
	}
}

func TestFileSourceStatus(t *testing.T) {
	yes, no := func() bool { return true }, func() bool { return false }
	for _, c := range []struct {
		keepsNothing bool
		file         func() bool
		want         string
	}{
		{false, yes, agentproto.FileNotNeeded},
		{true, yes, agentproto.FileReading},
		{true, no, agentproto.FileMissing},
	} {
		if got := fileSourceStatus(c.keepsNothing, c.file); got.State != c.want || got.Detail == "" {
			t.Errorf("%v: %+v", c, got)
		}
	}
}

func TestCollectionStatusSaysOnlyWhenTheCollectorCannotRun(t *testing.T) {
	if st := collectionStatus("windows", true, true, false, "access denied"); st == nil || st.State != agentproto.CollectionUnavailable || !strings.Contains(st.Detail, "access denied") {
		t.Fatalf("%+v", st)
	}
	if st := collectionStatus("plan9", true, true, false, ""); st == nil || st.State != agentproto.CollectionUnavailable {
		t.Fatalf("%+v", st)
	}
	for _, c := range []struct {
		goos             string
		held, on, active bool
		failure          string
	}{
		{"linux", true, true, false, ""},
		{"windows", true, true, false, ""},
		{"windows", true, false, false, "x"},
		{"windows", false, true, false, "x"},
		{"windows", true, true, true, "x"},
	} {
		if st := collectionStatus(c.goos, c.held, c.on, c.active, c.failure); st != nil {
			t.Errorf("%+v says %+v", c, st)
		}
	}
	var s logStatus
	now := time.Date(2026, 12, 5, 10, 0, 0, 0, time.UTC)
	s.setCollection(collectionStatus("windows", true, true, false, "access denied"))
	st, _ := s.due(now)
	if st == nil || st.Collection == nil {
		t.Fatal("the reason is not sent")
	}
	s.setCollection(nil)
	if st, _ := s.due(now); st != nil {
		t.Fatalf("a status with nothing to say is sent: %+v", st)
	}
}

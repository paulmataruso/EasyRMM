package logcollect

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/logblock"
)

func policy(t *testing.T, doc string) *Policy {
	t.Helper()
	cfg, err := agentproto.ParseLogSources(json.RawMessage(doc))
	if err != nil {
		t.Fatal(err)
	}
	return NewPolicy(cfg)
}

func TestPolicyTunesTheDefaultFilters(t *testing.T) {
	p := policy(t, `{"sources":{"windows.security":{"include":["4663"],"exclude":["4624"]},"windows.wmi":{"enabled":false},
		"windows.system":{"minLevel":"warn"}}}`)
	ev := func(src, id, level string) logblock.Event {
		return logblock.Event{Source: src, ID: id, Level: level, Fields: map[string]string{}}
	}
	for name, tc := range map[string]struct {
		e    logblock.Event
		want bool
	}{
		"an included code the default drops": {ev("windows.security", "4663", "info"), true},
		"an excluded code the default keeps": {ev("windows.security", "4624", "info"), false},
		"a default code":                     {ev("windows.security", "4720", "info"), true},
		"a source turned off":                {ev("windows.wmi", "5861", "info"), false},
		"its own code still kept":            {ev("windows.system", "7045", "info"), true},
		"a level it adds":                    {ev("windows.system", "9999", "warn"), true},
		"below it":                           {ev("windows.system", "9999", "info"), false},
		"an untuned source":                  {ev("windows.defender", "1116", "info"), true},
		"not kept by default":                {ev("windows.defender", "9999", "info"), false},
	} {
		if got := p.Keep(tc.e); got != tc.want {
			t.Errorf("%s: %v, want %v", name, got, tc.want)
		}
	}
	var none *Policy
	if !none.Keep(ev("windows.defender", "1116", "info")) || none.Keep(ev("windows.defender", "9999", "info")) {
		t.Error("a nil policy is the defaults")
	}
}

func TestCustomSourcesKeepWhatTheirFilterSays(t *testing.T) {
	p := policy(t, `{"custom":[{"name":"custom.all","unit":"a.service"},
		{"name":"custom.lvl","unit":"b.service","minLevel":"warn"},
		{"name":"custom.codes","channel":"Veeam Backup","include":["190"],"exclude":["191"],"sensitiveFields":["JobName"]}]}`)
	ev := func(src, id, level string) logblock.Event { return logblock.Event{Source: src, ID: id, Level: level} }
	if !p.Keep(ev("custom.all", "x", "info")) || p.Keep(ev("custom.lvl", "x", "info")) || !p.Keep(ev("custom.lvl", "x", "error")) {
		t.Error("levels")
	}
	if !p.Keep(ev("custom.codes", "190", "info")) || p.Keep(ev("custom.codes", "192", "info")) || p.Keep(ev("custom.codes", "191", "error")) {
		t.Error("codes")
	}
	e := p.Treat(logblock.Event{Source: "custom.codes", Message: "job Secret done", Fields: map[string]string{"JobName": "Secret", "Other": "1"}})
	if e.Sensitive["JobName"] != "Secret" || e.Fields["JobName"] != "" || e.Message != "" || e.Fields["Other"] != "1" {
		t.Errorf("a custom source's sensitive field: %+v", e)
	}
	if got := len(p.Readers()); got != 2 && got != 1 { // the unit ones on Linux, the channel one on Windows
		t.Errorf("readers: %d", got)
	}
}

func TestPolicyFileIsReadBeforeEachPass(t *testing.T) {
	sp := newSpool(t)
	evs := []logblock.Event{
		{Time: time.Now().Add(-time.Hour), Source: "windows.wmi", ID: "5861", Message: "a"},
		{Time: time.Now().Add(-time.Hour), Source: "windows.defender", ID: "1116", Message: "b"},
	}
	if err := os.WriteFile(filepath.Join(sp.Dir, SourcesFile), []byte(`{"sources":{"windows.wmi":{"enabled":false}}}`), 0o644); err != nil {
		t.Fatal(err)
	}
	c := &Collector{Readers: []Reader{&fakeReader{name: "r", events: evs}}, Spool: sp}
	if n := c.Pass(context.Background()); n != 1 {
		t.Errorf("blocks written with wmi off: %d, want 1", n)
	}
	// A damaged file keeps the defaults, with a warning.
	if err := os.WriteFile(filepath.Join(sp.Dir, SourcesFile), []byte(`{"sources":`), 0o644); err != nil {
		t.Fatal(err)
	}
	c2 := &Collector{Readers: []Reader{&fakeReader{name: "r2", events: evs}}, Spool: sp}
	if n := c2.Pass(context.Background()); n != 2 {
		t.Errorf("blocks written under a damaged file: %d, want both sources (defaults)", n)
	}
}

func TestWritePolicy(t *testing.T) {
	dir := t.TempDir()
	doc := json.RawMessage(`{"sources":{}}`)
	if changed, err := WritePolicy(dir, doc); !changed || err != nil {
		t.Fatalf("first write: %v %v", changed, err)
	}
	if changed, err := WritePolicy(dir, doc); changed || err != nil {
		t.Errorf("a second write changed the file: %v %v", changed, err)
	}
	if p, err := LoadPolicy(dir); p == nil || err != nil {
		t.Errorf("load: %v %v", p, err)
	}
	if changed, err := WritePolicy(dir, nil); !changed || err != nil {
		t.Errorf("removing: %v %v", changed, err)
	}
	if changed, _ := WritePolicy(dir, nil); changed {
		t.Error("removing twice changed")
	}
	if p, err := LoadPolicy(dir); p != nil || err != nil {
		t.Errorf("no file is the defaults: %v %v", p, err)
	}
}

func TestSyslogLinesAndTheJournalCheck(t *testing.T) {
	now := time.Date(2026, 12, 3, 12, 0, 0, 0, time.UTC)
	e, ok := parseSyslog("Dec  3 10:11:12 web1 sshd[1234]: Failed password for root from 1.2.3.4", now)
	if !ok || e.ID != "sshd" || e.Fields["pid"] != "1234" || e.Fields["host"] != "web1" || e.Source != SourceFile || e.Time.Hour() != 10 {
		t.Errorf("sshd line: %+v %v", e, ok)
	}
	if e, ok := parseSyslog("Dec 31 23:59:59 h su: x", now); !ok || e.Time.Year() != 2025 {
		t.Errorf("last year's month: %+v", e)
	}
	if _, ok := parseSyslog("garbage", now); ok {
		t.Error("garbage parsed")
	}
	dir := t.TempDir()
	conf := filepath.Join(dir, "journald.conf")
	sock := filepath.Join(dir, "socket")
	drop := filepath.Join(dir, "journald.conf.d")
	if !journalKeepsNothing(conf, drop, sock) {
		t.Error("no journald socket means the journal keeps nothing")
	}
	_ = os.WriteFile(sock, nil, 0o644)
	_ = os.WriteFile(conf, []byte("[Journal]\nStorage=auto\n"), 0o644)
	if journalKeepsNothing(conf, drop, sock) {
		t.Error("Storage=auto keeps messages")
	}
	_ = os.MkdirAll(drop, 0o755)
	_ = os.WriteFile(filepath.Join(drop, "50-none.conf"), []byte("[Journal]\nStorage=none\n"), 0o644)
	if !journalKeepsNothing(conf, drop, sock) {
		t.Error("a drop-in's Storage=none was missed")
	}
}

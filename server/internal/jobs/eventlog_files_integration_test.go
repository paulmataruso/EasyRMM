//go:build integration

package jobs

import (
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/csv"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/eventrules"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// An agent that has version 2 of the viewer and can hand files back.
var filesAccepts = append([]string{agentproto.CapJobFiles}, manageAccepts...)

type filesFixture struct {
	*manageFixture
}

func newFilesFixture(t *testing.T) *filesFixture {
	t.Helper()
	m := newManageFixture(t)
	if _, err := m.svc.Poll(m.ctx, m.pc, filesAccepts); err != nil {
		t.Fatal(err)
	}
	return &filesFixture{m}
}

func (f *filesFixture) askQuery(c access.Caller, r EventlogRequest) (*EventlogRun, error) {
	r.DeviceID = f.pc
	return f.svc.CreateEventlogQuery(f.ctx, c, r)
}

func (f *filesFixture) mustQuery(c access.Caller, r EventlogRequest) *EventlogRun {
	f.t.Helper()
	run, err := f.askQuery(c, r)
	if err != nil {
		f.t.Fatal(err)
	}
	return run
}

// deliverFiles gives the poll to an agent that hands files back and starts the run.
func (f *filesFixture) deliverFiles() agentproto.JobPayload {
	f.t.Helper()
	resp, err := f.svc.Poll(f.ctx, f.pc, filesAccepts)
	if err != nil {
		f.t.Fatal(err)
	}
	if len(resp.Jobs) != 1 {
		f.t.Fatalf("%d jobs delivered", len(resp.Jobs))
	}
	p, err := agentproto.VerifyJob(f.key, resp.Jobs[0], f.pc.String(), time.Now())
	if err != nil {
		f.t.Fatal(err)
	}
	if _, err := f.svc.Start(f.ctx, f.pc, uuid.MustParse(p.RunID)); err != nil {
		f.t.Fatal(err)
	}
	return p
}

// pollOnly polls as an agent that hands files back and does nothing with the jobs.
func (f *filesFixture) pollOnly() {
	f.t.Helper()
	if _, err := f.svc.Poll(f.ctx, f.pc, filesAccepts); err != nil {
		f.t.Fatal(err)
	}
}

func sum(b []byte) string {
	h := sha256.Sum256(b)
	return hex.EncodeToString(h[:])
}

// upload sends a file in chunks of 1 MiB as the agent does.
func (f *filesFixture) upload(run uuid.UUID, name string, data []byte) error {
	total := (len(data) + agentproto.FileChunk - 1) / agentproto.FileChunk
	for i := 0; i < total; i++ {
		end := min((i+1)*agentproto.FileChunk, len(data))
		err := f.svc.StageFile(f.ctx, f.pc, run, FileUpload{Name: name, Index: i, Total: total, Size: int64(len(data)), SHA256: sum(data)}, data[i*agentproto.FileChunk:end])
		if err != nil {
			return err
		}
	}
	return nil
}

func (f *filesFixture) fileStatus(run uuid.UUID) string {
	return f.str(`SELECT coalesce(string_agg(status, ','), '') FROM eventlog_files WHERE run_id = $1`, run)
}

func gz(t *testing.T, lines ...string) []byte {
	t.Helper()
	var b bytes.Buffer
	w := gzip.NewWriter(&b)
	for _, l := range lines {
		if _, err := w.Write([]byte(l + "\n")); err != nil {
			t.Fatal(err)
		}
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func fileResult(op, kind, name string, data []byte, count int64) []string {
	return []string{
		line(eventrules.Begin{T: eventrules.LineBegin, V: 1, Op: op, Rules: 1, AgentVersion: "1.5.0", Arch: "x64", Clock: evClock()}),
		line(eventrules.FileLine{T: eventrules.LineFile, Kind: kind, Name: name, Size: int64(len(data)), SHA256: sum(data), Count: count}),
		line(eventrules.End{T: eventrules.LineEnd, Complete: true, StoppedBy: eventrules.StopEnd}),
	}
}

func jsonlEvents(t *testing.T, mut func(i int, e *eventrules.Event)) []string {
	t.Helper()
	var out []string
	for i, x := range []string{
		evXML(3, "System", "Svc", 7036, evTime(0), `<EventData><Data Name="param1">=HYPERLINK("http://x")</Data></EventData>`),
		evXML(2, "System", "Svc", 4688, evTime(-1), `<EventData><Data Name="CommandLine">run --password=hunter2-marker</Data></EventData><RenderingInfo><Message>run --password=hunter2-marker</Message></RenderingInfo>`),
		evXML(1, "System", "Svc", 7036, evTime(-2), ``),
	} {
		e := evLine(t, "System", x)
		if i == 0 {
			e.Message = "=SUM(1+1)"
		}
		if mut != nil {
			mut(i, &e)
		}
		out = append(out, line(e))
	}
	return out
}

// The events of these tests happened an hour or two ago, and the agent's clock is now: the checks that an event lies within the
// time filter's seven days (and near the clock) must not depend on the date the tests were written.
var evBase = time.Now().UTC().Truncate(time.Minute).Add(-2 * time.Hour)

func evTime(minutes int) string {
	return evBase.Add(time.Duration(minutes) * time.Minute).Format("2006-01-02T15:04:05.000Z")
}

func evClock() string { return evBase.Add(65 * time.Minute).Format(time.RFC3339) }

var fileReq = EventlogRequest{Op: "file", Format: "jsonl", Channels: []string{"System"}, Time: &eventrules.TimeFilter{Last: "7d"}}

func TestSliceTwoOperationsNeedVersionTwoAndAreRecorded(t *testing.T) {
	f := newFilesFixture(t)
	week := &eventrules.TimeFilter{Last: "7d"}
	// A count and a list of archives need version 2 of the builtin.
	done := func() { f.exec(`UPDATE job_runs SET status = 'canceled', finished_at = now()`) }
	sum1 := f.mustQuery(f.tech, EventlogRequest{Op: "summary", Channels: []string{"System"}, Time: week, IDs: []eventrules.IDRange{{From: 41}}})
	if k := f.str(`SELECT lane||' '||array_to_string(requires, ',') FROM jobs WHERE id = $1`, sum1.JobID); k != "quick job.structured,builtin.eventlog.v2" {
		t.Errorf("the count's job: %s", k)
	}
	if n := f.str(`SELECT count(*)::text FROM audit_log WHERE action = 'eventlog.query' AND details->>'operation' = 'summary'`); n != "1" {
		t.Errorf("%s count records", n)
	}
	f.mustQuery(f.tech, EventlogRequest{Op: "archives"})
	done()
	if _, err := f.askQuery(f.tech, EventlogRequest{Op: "summary", Channels: []string{"System"}}); !isInvalid(err) {
		t.Errorf("a count with no range: %v", err)
	}
	old := f.device(f.hq, "PC-V1", "windows")
	if _, err := f.svc.Poll(f.ctx, old, eventlogAccepts); err != nil {
		t.Fatal(err)
	}
	_, err := f.svc.CreateEventlogQuery(f.ctx, f.tech, EventlogRequest{DeviceID: old, Op: "summary", Channels: []string{"System"}, Time: week})
	fieldErr(t, err, "deviceIds", "PC-V1's agent cannot")

	// An export of a filter is recorded as eventlog.export, and has pages.
	done()
	exp := f.mustQuery(f.tech, EventlogRequest{Op: "export", Channels: []string{"System"}, Time: week})
	if n := f.str(`SELECT count(*)::text FROM audit_log WHERE action = 'eventlog.export' AND details->>'operation' = 'export'`); n != "1" {
		t.Errorf("%s export records", n)
	}
	f.pollOnly()
	f.answer(exp.RunID, agentproto.RunSucceeded, []string{
		line(eventrules.Begin{T: eventrules.LineBegin, V: 1, Op: "export", Rules: 1, AgentVersion: "1.5.0", Clock: evClock()}),
		line(eventrules.End{T: eventrules.LineEnd, Complete: true, StoppedBy: eventrules.StopPage, Cursor: &eventrules.Cursor{Channels: []eventrules.ChannelCursor{{Channel: "System", Record: 9}}}}),
	})
	if _, err := f.svc.CreateEventlogQuery(f.ctx, f.tech, EventlogRequest{DeviceID: f.pc, PreviousRunID: &exp.RunID}); err != nil {
		t.Errorf("the next part of an export: %v", err)
	}

	// A file needs the agent to hand files back, runs in the normal lane, and is
	// one at a time on a computer.
	noFiles := f.device(f.hq, "PC-NOFILES", "windows")
	if _, err := f.svc.Poll(f.ctx, noFiles, manageAccepts); err != nil {
		t.Fatal(err)
	}
	r := fileReq
	r.DeviceID = noFiles
	_, err = f.svc.CreateEventlogQuery(f.ctx, f.tech, r)
	fieldErr(t, err, "deviceIds", "PC-NOFILES's agent cannot")
	file := f.mustQuery(f.tech, fileReq)
	if k := f.str(`SELECT coalesce(lane, '')||' '||timeout_seconds||' '||array_to_string(requires, ',') FROM jobs WHERE id = $1`, file.JobID); k !=
		" 600 job.structured,builtin.eventlog.v2,job.files" {
		t.Errorf("the file's job: %s", k)
	}
	_, err = f.askQuery(f.other, fileReq)
	if x, ok := apperr.As(err); !ok || x.Code != "export_open" {
		t.Errorf("a second file on a computer: %v", err)
	}
	// A search is not held behind it (a file is not in the quick lane).
	f.mustQuery(f.tech, EventlogRequest{Op: "query", Channels: []string{"System"}})
	// An .evtx cannot be masked: permission to see sensitive data, and a step-up.
	evtx := EventlogRequest{Op: "file", Format: "evtx", Channels: []string{"System"}, Time: week}
	if _, err := f.askQuery(f.tech, evtx); !isInvalid(err) {
		t.Errorf("an .evtx for a technician: %v", err)
	}
	evtx.Sensitive = true
	f.svc.SetStepUp(stepUpStub{err: errors.New("too old")})
	if _, err := f.askQuery(f.orgAdmin, evtx); err == nil || !strings.Contains(err.Error(), "too old") {
		t.Errorf("an .evtx without a step-up: %v", err)
	}
	f.svc.SetStepUp(stepUpStub{})
	two := f.device(f.hq, "PC-2", "windows")
	if _, err := f.svc.Poll(f.ctx, two, filesAccepts); err != nil {
		t.Fatal(err)
	}
	evtx.DeviceID = two
	if _, err := f.svc.CreateEventlogQuery(f.ctx, f.orgAdmin, evtx); err != nil {
		t.Errorf("an .evtx for an organization administrator: %v", err)
	}
}

func TestFileOfLinesIsStagedCheckedRedactedAndDownloadedAsCSV(t *testing.T) {
	f := newFilesFixture(t)
	run := f.mustQuery(f.tech, fileReq)
	p := f.deliverFiles()
	if p.Lane != "" {
		t.Errorf("lane %q", p.Lane)
	}
	data := gz(t, jsonlEvents(t, nil)...)
	name := "EasyRMM-events-System-20261203T100000Z.jsonl.gz"

	// Chunks from another device, for a name this run may not hand back, or that
	// do not agree, are refused; the answers the agent does not retry say so.
	if err := f.svc.StageFile(f.ctx, f.device(f.hq, "OTHER", "windows"), uuid.MustParse(p.RunID), FileUpload{Name: name, Index: 0, Total: 1, Size: int64(len(data)), SHA256: sum(data)}, data); !errors.Is(err, ErrRunNotFound) {
		t.Errorf("another device's chunk: %v", err)
	}
	for label, u := range map[string]FileUpload{
		"a name with a path":  {Name: "../x.jsonl.gz", Index: 0, Total: 1, Size: int64(len(data)), SHA256: sum(data)},
		"the wrong extension": {Name: "x.zip", Index: 0, Total: 1, Size: int64(len(data)), SHA256: sum(data)},
		"a wrong chunk count": {Name: name, Index: 0, Total: 2, Size: int64(len(data)), SHA256: sum(data)},
	} {
		if err := f.svc.StageFile(f.ctx, f.pc, uuid.MustParse(p.RunID), u, data); err == nil {
			t.Errorf("%s was kept", label)
		}
	}
	if err := f.upload(run.RunID, name, data); err != nil {
		t.Fatal(err)
	}
	if s := f.fileStatus(run.RunID); s != "staged" {
		t.Fatalf("status %s", s)
	}
	// A chunk sent again is kept once.
	if err := f.upload(run.RunID, name, data); err != nil {
		t.Fatalf("again: %v", err)
	}
	f.answer(run.RunID, agentproto.RunSucceeded, fileResult("file", "jsonl", name, data, 3))
	if s := f.fileStatus(run.RunID); s != "checking" {
		t.Fatalf("after the result: %s", s)
	}
	if err := f.svc.CheckFiles(f.ctx); err != nil {
		t.Fatal(err)
	}
	if s := f.fileStatus(run.RunID); s != "ready" {
		t.Fatalf("after the check: %s", s)
	}
	if n := f.str(`SELECT count(*)::text FROM eventlog_file_chunks c JOIN eventlog_files f ON f.id = c.file_id WHERE f.run_id = $1 AND c.part = 'staged'`, run.RunID); n != "0" {
		t.Errorf("%s staged chunks left", n)
	}
	v := readView(t, f.eventlogFixture, f.tech, run.RunID)
	if len(v.Files) != 1 || v.Files[0].Status != "ready" || v.Files[0].Events != 3 || v.Files[0].Kind != "jsonl" {
		t.Fatalf("the view: %+v", v.Files)
	}
	id := v.Files[0].ID

	// Only its asker downloads it.
	if _, err := f.svc.DownloadEventlogFile(f.ctx, f.other, id, "csv"); !errors.Is(err, apperr.Forbidden()) {
		t.Errorf("another person: %v", err)
	}
	before := f.count(`SELECT count(*) FROM audit_log WHERE action = 'eventlog.export' AND details->>'file' = $1`, name)
	d, err := f.svc.DownloadEventlogFile(f.ctx, f.tech, id, "csv")
	if err != nil {
		t.Fatal(err)
	}
	// The record is written before the first byte.
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'eventlog.export' AND details->>'file' = $1`, name); n != before+1 {
		t.Errorf("the record came after the download: %d", n)
	}
	var out bytes.Buffer
	if err := d.Stream(&out); err != nil {
		t.Fatal(err)
	}
	rows, err := csv.NewReader(&out).ReadAll()
	if err != nil || len(rows) != 4 || rows[0][0] != "Time (UTC)" {
		t.Fatalf("csv: %v %v", err, rows)
	}
	body := strings.Join(func() (all []string) {
		for _, r := range rows {
			all = append(all, r...)
		}
		return
	}(), "|")
	if strings.Contains(body, "hunter2-marker") {
		t.Error("a command line is in a technician's file")
	}
	if !strings.Contains(body, "'=SUM(1+1)") {
		t.Errorf("a cell that begins with = is not neutralized: %s", body)
	}
	// JSON lines as it was checked.
	d, err = f.svc.DownloadEventlogFile(f.ctx, f.tech, id, "jsonl")
	if err != nil {
		t.Fatal(err)
	}
	out.Reset()
	if err := d.Stream(&out); err != nil || d.Length != int64(out.Len()) {
		t.Fatalf("jsonl: %v %d %d", err, d.Length, out.Len())
	}
	zr, err := gzip.NewReader(&out)
	if err != nil {
		t.Fatal(err)
	}
	all, _ := io.ReadAll(zr)
	if strings.Contains(string(all), "hunter2-marker") || strings.Count(string(all), "\n") != 3 {
		t.Errorf("the checked file: %s", all)
	}
}

func TestFileOfLinesThatBreaksARuleIsRefusedAndItsChunksGo(t *testing.T) {
	f := newFilesFixture(t)
	for name, tc := range map[string]struct {
		lines  []string
		reason string
	}{
		"a Security event": {jsonlEvents(t, func(i int, e *eventrules.Event) {
			if i == 1 {
				x := evXML(2, "Security", "Svc", 4624, evTime(-1), "")
				*e = evLine(t, "System", x)
			}
		}), "broke a rule"},
		"a line over 8 KiB": {append(jsonlEvents(t, nil), line(map[string]any{"t": "event", "log": "System", "pad": strings.Repeat("x", 9000)})), "over 8 KiB"},
		"not an event":      {[]string{`{"t":"begin"}`}, "not an event"},
		"a changed field": {jsonlEvents(t, func(i int, e *eventrules.Event) {
			if i == 0 {
				e.ID = 9999
			}
		}), "did not match"},
	} {
		run := f.mustQuery(f.tech, fileReq)
		f.deliverFiles()
		data := gz(t, tc.lines...)
		fn := "x-" + strings.ReplaceAll(name, " ", "-") + ".jsonl.gz"
		if err := f.upload(run.RunID, fn, data); err != nil {
			t.Fatal(err)
		}
		f.answer(run.RunID, agentproto.RunSucceeded, fileResult("file", "jsonl", fn, data, 3))
		if err := f.svc.CheckFiles(f.ctx); err != nil {
			t.Fatal(err)
		}
		if s := f.fileStatus(run.RunID); s != "refused" {
			t.Errorf("%s: %s", name, s)
		}
		if r := f.str(`SELECT reason FROM eventlog_files WHERE run_id = $1`, run.RunID); !strings.Contains(r, tc.reason) {
			t.Errorf("%s: reason %q", name, r)
		}
		if n := f.count(`SELECT count(*) FROM eventlog_file_chunks c JOIN eventlog_files fl ON fl.id = c.file_id WHERE fl.run_id = $1`, run.RunID); n != 0 {
			t.Errorf("%s: %d chunks kept", name, n)
		}
		v := readView(t, f.eventlogFixture, f.tech, run.RunID)
		if len(v.Files) != 1 || v.Files[0].Status != "refused" || v.Files[0].Reason == "" {
			t.Errorf("%s: view %+v", name, v.Files)
		}
		id := v.Files[0].ID
		if _, err := f.svc.DownloadEventlogFile(f.ctx, f.tech, id, "csv"); err == nil {
			t.Errorf("%s: a refused file was served", name)
		}
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'eventlog.refused_on_device'`); n < 1 {
		t.Errorf("%d refused_on_device records", n)
	}
}

func TestUploadsAreHeldToWhatTheRunMayHandBack(t *testing.T) {
	f := newFilesFixture(t)
	run := f.mustQuery(f.tech, fileReq)
	p := f.deliverFiles()
	data := gz(t, jsonlEvents(t, nil)...)
	// The SHA-256 of the whole is checked when the last chunk is in.
	err := f.svc.StageFile(f.ctx, f.pc, uuid.MustParse(p.RunID), FileUpload{Name: "a.jsonl.gz", Index: 0, Total: 1, Size: int64(len(data)), SHA256: strings.Repeat("0", 64)}, data)
	if err != nil {
		t.Fatal(err)
	}
	if s := f.fileStatus(run.RunID); s != "refused" {
		t.Errorf("a file that arrived changed: %s", s)
	}
	// A run hands back one file.
	err = f.svc.StageFile(f.ctx, f.pc, uuid.MustParse(p.RunID), FileUpload{Name: "b.jsonl.gz", Index: 0, Total: 1, Size: int64(len(data)), SHA256: sum(data)}, data)
	if x, ok := apperr.As(err); !ok || x.Code != "file_refused" {
		t.Errorf("a second file: %v", err)
	}
	// A result that names a file that did not arrive fails the run.
	f.answer(run.RunID, agentproto.RunSucceeded, fileResult("file", "jsonl", "a.jsonl.gz", data, 3))
	if s := f.str(`SELECT status FROM job_runs WHERE id = $1`, run.RunID); s != "failed" {
		t.Errorf("a result naming a file that is not there: %s", s)
	}
	// A run that is not open takes no chunk.
	err = f.svc.StageFile(f.ctx, f.pc, uuid.MustParse(p.RunID), FileUpload{Name: "a.jsonl.gz", Index: 0, Total: 1, Size: int64(len(data)), SHA256: sum(data)}, data)
	if err == nil {
		t.Error("a chunk for a finished run was kept")
	}
	// A query run hands back no file.
	q := f.mustQuery(f.tech, EventlogRequest{Op: "query", Channels: []string{"System"}})
	f.deliverFiles()
	err = f.svc.StageFile(f.ctx, f.pc, q.RunID, FileUpload{Name: "a.zip", Index: 0, Total: 1, Size: int64(len(data)), SHA256: sum(data)}, data)
	if x, ok := apperr.As(err); !ok || x.Code != "file_refused" {
		t.Errorf("a file for a query: %v", err)
	}
}

func TestStorageLimitRefusesAndPurgeRemovesFiles(t *testing.T) {
	f := newFilesFixture(t)
	if used, limit, err := f.svc.FilesUsage(f.ctx); err != nil || used != 0 || limit != DefaultFilesLimit {
		t.Fatalf("%d %d %v", used, limit, err)
	}
	if err := f.svc.SetFilesLimit(f.ctx, uuid.Nil, 1); !isInvalid(err) {
		t.Errorf("a tiny limit: %v", err)
	}
	f.exec(`INSERT INTO settings (key, value) VALUES ('eventlog.files_limit', '100'::jsonb)`)
	run := f.mustQuery(f.tech, fileReq)
	p := f.deliverFiles()
	data := gz(t, jsonlEvents(t, nil)...)
	err := f.svc.StageFile(f.ctx, f.pc, uuid.MustParse(p.RunID), FileUpload{Name: "a.jsonl.gz", Index: 0, Total: 1, Size: int64(len(data)), SHA256: sum(data)}, data)
	if x, ok := apperr.As(err); !ok || x.Code != "storage_full" {
		t.Fatalf("a full store: %v", err)
	}
	f.exec(`UPDATE settings SET value = '10485760'::jsonb WHERE key = 'eventlog.files_limit'`)
	if err := f.upload(run.RunID, "a.jsonl.gz", data); err != nil {
		t.Fatal(err)
	}
	if used, limit, _ := f.svc.FilesUsage(f.ctx); used != int64(len(data)) || limit != 10<<20 {
		t.Errorf("usage %d of %d", used, limit)
	}
	f.exec(`UPDATE eventlog_files SET expires_at = now() - interval '1 minute'`)
	pg, err := f.svc.Purge(f.ctx)
	if err != nil || pg.Files != 1 {
		t.Fatalf("%+v %v", pg, err)
	}
	if n := f.count(`SELECT count(*) FROM eventlog_file_chunks`); n != 0 {
		t.Errorf("%d chunks left after the purge", n)
	}
}

func TestClearBackupIsKeptForDownloadAndTheAlertNamesTheRecord(t *testing.T) {
	f := newFilesFixture(t)
	clr := EventlogManageRequest{Op: "clear", Channel: "Microsoft-Windows-X/Operational", Agreed: true, TypedDevice: "PC-12", TypedChannel: "Microsoft-Windows-X/Operational"}
	run := f.mustAsk(f.siteAdmin, clr)
	p := f.deliverFiles()
	backup := make([]byte, agentproto.FileChunk+10)
	for i := range backup {
		backup[i] = byte(i * 7)
	}
	name := "EasyRMM-cleared-Microsoft-Windows-X-Operational-20261203T100000Z.zip"
	if err := f.svc.StageFile(f.ctx, f.pc, uuid.MustParse(p.RunID), FileUpload{Name: "x.jsonl.gz", Index: 0, Total: 1, Size: 3, SHA256: sum([]byte("abc"))}, []byte("abc")); err == nil {
		t.Error("a clear took a file of lines")
	}
	if err := f.upload(run.RunID, name, backup); err != nil {
		t.Fatal(err)
	}
	cl := eventrules.Cleared{T: eventrules.LineCleared, Channel: clr.Channel, CountBefore: 120, SizeBefore: 1 << 20, Backup: strings.TrimSuffix(name, ".zip") + ".evtx",
		BackupSize: 4096, BackupSHA256: strings.Repeat("ab", 32), Cleared: true}
	f.answer(run.RunID, agentproto.RunSucceeded, []string{
		line(eventrules.Begin{T: eventrules.LineBegin, V: 1, Op: "clear", Rules: 1, AgentVersion: "1.5.0", Clock: evClock()}), line(cl),
		line(eventrules.FileLine{T: eventrules.LineFile, Kind: "backup", Name: name, Size: int64(len(backup)), SHA256: sum(backup)}),
		line(eventrules.End{T: eventrules.LineEnd, Complete: true, StoppedBy: eventrules.StopEnd})})
	if s := f.fileStatus(run.RunID); s != "ready" {
		t.Fatalf("the backup: %s", s)
	}
	v, err := f.svc.ReadEventlogResult(f.ctx, f.siteAdmin, run.RunID)
	if err != nil || len(v.Files) != 1 || v.Files[0].Kind != "backup" {
		t.Fatalf("%+v %v", v, err)
	}
	id := v.Files[0].ID

	// It needs permission to see sensitive data and a step-up, besides eventlog.manage.
	if _, err := f.svc.DownloadEventlogFile(f.ctx, f.siteAdmin, id, ""); !errors.Is(err, apperr.Forbidden()) {
		t.Errorf("a site administrator (no sensitive permission): %v", err)
	}
	if _, err := f.svc.DownloadEventlogFile(f.ctx, f.tech, id, ""); !errors.Is(err, apperr.Forbidden()) {
		t.Errorf("a technician: %v", err)
	}
	f.svc.SetStepUp(stepUpStub{err: errors.New("too old")})
	if _, err := f.svc.DownloadEventlogFile(f.ctx, f.orgAdmin, id, ""); err == nil || !strings.Contains(err.Error(), "too old") {
		t.Errorf("without a step-up: %v", err)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'eventlog.export' AND details->>'kind' = 'backup'`); n != 0 {
		t.Errorf("a refused download was recorded as served: %d", n)
	}
	f.svc.SetStepUp(stepUpStub{})
	d, err := f.svc.DownloadEventlogFile(f.ctx, f.orgAdmin, id, "")
	if err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'eventlog.export' AND details->>'kind' = 'backup' AND details->>'steppedUp' = 'true'`); n != 1 {
		t.Errorf("%d records of the download", n)
	}
	var out bytes.Buffer
	if err := d.Stream(&out); err != nil || !bytes.Equal(out.Bytes(), backup) || d.Length != int64(len(backup)) || d.ContentType != "application/zip" {
		t.Fatalf("the backup streamed wrong: %v %d", err, out.Len())
	}
	// A chunk changed in the store is noticed as the file streams.
	f.asOwner(`UPDATE eventlog_file_chunks SET data = set_byte(data, 5, 1) WHERE file_id = $1 AND idx = 0`, id)
	d, err = f.svc.DownloadEventlogFile(f.ctx, f.orgAdmin, id, "")
	if err != nil {
		t.Fatal(err)
	}
	if err := d.Stream(io.Discard); err == nil {
		t.Error("a changed chunk was streamed as good")
	}

	// The alert names the eventlog.clear record and the person.
	a := f.str(`SELECT severity||' | '||kind||' | '||detail FROM alerts WHERE device_id = $1 AND kind = 'log_cleared'`, f.pc)
	rec := f.str(`SELECT id::text FROM audit_log WHERE action = 'eventlog.clear' AND target_id = $1`, run.RunID)
	if !strings.Contains(a, "critical | log_cleared") || !strings.Contains(a, "audit record "+rec+", eventlog.clear") || !strings.Contains(a, "siteadmin@example.com") ||
		!strings.Contains(a, "Microsoft-Windows-X/Operational") {
		t.Errorf("the alert: %s", a)
	}
}

func TestExportOfAResultIsMaskedNeutralisedAndRecorded(t *testing.T) {
	f := newFilesFixture(t)
	run := f.mustQuery(f.tech, EventlogRequest{Op: "query", Channels: []string{"System"}})
	f.pollOnly()
	f.answer(run.RunID, agentproto.RunSucceeded, resultLines("query", func() []eventrules.Event {
		var evs []eventrules.Event
		for _, l := range jsonlEvents(t, nil) {
			var e eventrules.Event
			if err := json.Unmarshal([]byte(l), &e); err != nil {
				t.Fatal(err)
			}
			evs = append(evs, e)
		}
		return evs
	}(), nil))
	d, err := f.svc.ExportEventlogResult(f.ctx, f.tech, run.RunID, "csv", nil)
	if err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	if err := d.Stream(&out); err != nil {
		t.Fatal(err)
	}
	s := out.String()
	if strings.Contains(s, "hunter2-marker") || !strings.Contains(s, "'=SUM(1+1)") || strings.Count(s, "\n") != 4 || !strings.HasSuffix(d.Filename, ".csv") {
		t.Errorf("csv: %s", s)
	}
	// Selected events only.
	d, err = f.svc.ExportEventlogResult(f.ctx, f.tech, run.RunID, "jsonl", []string{"system:3"})
	if err != nil {
		t.Fatal(err)
	}
	out.Reset()
	if err := d.Stream(&out); err != nil || strings.Count(out.String(), "\n") != 1 || !strings.Contains(out.String(), `"record":3`) {
		t.Errorf("selected: %v %s", err, out.String())
	}
	if _, err := f.svc.ExportEventlogResult(f.ctx, f.tech, run.RunID, "jsonl", []string{"system:99"}); err == nil {
		t.Error("an export of nothing")
	}
	if _, err := f.svc.ExportEventlogResult(f.ctx, f.tech, run.RunID, "xml", nil); !isInvalid(err) {
		t.Errorf("a format: %v", err)
	}
	// Only the person who asked reads the result.
	if _, err := f.svc.ExportEventlogResult(f.ctx, f.other, run.RunID, "csv", nil); err == nil {
		t.Error("another person exported the result")
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'eventlog.export' AND details->>'run' = $1`, run.RunID.String()); n != 2 {
		t.Errorf("%d export records", n)
	}
}

func TestSavedSearchesAreOwnedNamedLimitedAndNeverKeepText(t *testing.T) {
	f := newFilesFixture(t)
	req := SavedSearchRequest{Name: " Spooler errors ", HasText: true, Filter: SavedFilter{Channels: []string{"System", "system"}, Levels: []int{2},
		Time: &eventrules.TimeFilter{Last: "24h"}}}
	v, err := f.svc.CreateSavedSearch(f.ctx, f.tech, req)
	if err != nil || v.Name != "Spooler errors" || len(v.Filter.Channels) != 1 || !v.HasText {
		t.Fatalf("%+v %v", v, err)
	}
	if _, err := f.svc.CreateSavedSearch(f.ctx, f.tech, SavedSearchRequest{Name: "SPOOLER ERRORS", Filter: req.Filter}); err == nil {
		t.Error("two searches of one name")
	} else if x, ok := apperr.As(err); !ok || x.Code != "name_taken" {
		t.Errorf("the second name: %v", err)
	}
	if n := f.count(`SELECT count(*) FROM eventlog_saved_searches WHERE filter::text ILIKE '%text%'`); n != 0 {
		t.Errorf("the text is kept: %d", n)
	}
	for label, r := range map[string]SavedSearchRequest{
		"no name":      {Filter: req.Filter},
		"no channel":   {Name: "x", Filter: SavedFilter{}},
		"a bad level":  {Name: "y", Filter: SavedFilter{Channels: []string{"System"}, Levels: []int{9}}},
		"a long name":  {Name: strings.Repeat("n", 101), Filter: req.Filter},
		"a bad window": {Name: "z", Filter: SavedFilter{Channels: []string{"System"}, Time: &eventrules.TimeFilter{Last: "2h"}}},
	} {
		if _, err := f.svc.CreateSavedSearch(f.ctx, f.tech, r); !isInvalid(err) {
			t.Errorf("%s: %v", label, err)
		}
	}
	// Another person sees and deletes none of them.
	if l, err := f.svc.ListSavedSearches(f.ctx, f.other); err != nil || len(l) != 0 {
		t.Errorf("another person's list: %v %v", l, err)
	}
	if err := f.svc.DeleteSavedSearch(f.ctx, f.other, v.ID); err == nil {
		t.Error("another person deleted it")
	}
	if l, err := f.svc.ListSavedSearches(f.ctx, f.tech); err != nil || len(l) != 1 || l[0].ID != v.ID {
		t.Errorf("the list: %v %v", l, err)
	}
	// A person who cannot use the viewer anywhere keeps none.
	nobody := f.user("nobody@example.com")
	if _, err := f.svc.ListSavedSearches(f.ctx, nobody); err == nil {
		t.Error("a person with no event viewer listed searches")
	}
	// Fifty at most.
	for i := 1; i < MaxSavedSearches; i++ {
		if _, err := f.svc.CreateSavedSearch(f.ctx, f.tech, SavedSearchRequest{Name: "s" + string(rune('A'+i%26)) + strings.Repeat("x", i), Filter: req.Filter}); err != nil {
			t.Fatalf("search %d: %v", i, err)
		}
	}
	if _, err := f.svc.CreateSavedSearch(f.ctx, f.tech, SavedSearchRequest{Name: "one too many", Filter: req.Filter}); err == nil {
		t.Error("a 51st saved search")
	}
	if err := f.svc.DeleteSavedSearch(f.ctx, f.tech, v.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.CreateSavedSearch(f.ctx, f.tech, SavedSearchRequest{Name: "now it fits", Filter: req.Filter}); err != nil {
		t.Fatal(err)
	}
}

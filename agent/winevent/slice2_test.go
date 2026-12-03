package winevent

import (
	"archive/zip"
	"bufio"
	"compress/gzip"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/eventrules"
)

// The fake backend's slice 2 and 5 parts.
func (f *fakeBackend) Archives() ([]ArchiveInfo, error) { return f.archives, nil }

func (f *fakeBackend) FreeAt(string) (uint64, error) { return f.free, f.freeErr }

func (f *fakeBackend) ExportLog(ch, q, path string) error {
	f.exports = append(f.exports, q)
	if f.exportErr != nil {
		return f.exportErr
	}
	if err := os.WriteFile(path, []byte("evtx of "+ch), 0o600); err != nil {
		return err
	}
	meta := filepath.Join(filepath.Dir(path), "LocaleMetaData")
	if err := os.MkdirAll(meta, 0o700); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(meta, "x_en-US.MTA"), []byte("meta"), 0o600)
}

func twoProviders(channel string, n int) []string {
	var out []string
	for i := 1; i <= n; i++ {
		prov, id := "Svc", 100
		if i%3 == 0 {
			prov, id = "Other", 200
		}
		ts := t0.Add(time.Duration(i) * time.Hour).Format("2006-01-02T15:04:05.000000000Z")
		out = append(out, xmlEvent(i, channel, prov, id, ts, ""))
	}
	return out
}

func TestArchivesAreListedWithTheirChannelAndSecurityOnesNeedPermission(t *testing.T) {
	be := newBackend()
	be.archives = []ArchiveInfo{
		{Name: "Archive-System-2026-11-01-10-00-00-000", Size: 5 << 20, Modified: t0},
		{Name: "Archive-Security-2026-11-02-10-00-00-000", Size: 9 << 20, Modified: t0.Add(time.Hour)},
		{Name: "Archive-Microsoft-Windows-Foo%4Operational-2026-11-03-10-00-00-000", Size: 1 << 20, Modified: t0.Add(2 * time.Hour)},
		{Name: "Archive-..\\x-2026-11-03-10-00-00-000", Size: 1, Modified: t0},
	}
	o := exec(t, be, eventrules.Input{Op: eventrules.OpArchives}, Options{})
	if len(o.res.Archives) != 2 || o.res.Archives[0].Channel != "Microsoft-Windows-Foo/Operational" || o.res.Archives[1].Channel != "System" {
		t.Fatalf("archives: %+v", o.res.Archives)
	}
	o = exec(t, be, eventrules.Input{Op: eventrules.OpArchives, Sensitive: true}, Options{})
	if len(o.res.Archives) != 3 || o.res.Archives[1].Channel != "Security" {
		t.Fatalf("with permission: %+v", o.res.Archives)
	}
	if _, err := eventrules.CheckResult(eventrules.Input{V: 2, Op: eventrules.OpArchives, Sensitive: true}, o.res, t0); err != nil {
		t.Fatal(err)
	}
}

func TestSummaryCountsPerProviderIDLevelAndHourWithoutMessages(t *testing.T) {
	be := newBackend()
	be.logs["System"] = &fakeLog{events: twoProviders("System", 9), info: LogInfo{Known: true, Created: t0, Oldest: 1}}
	be.now = t0.Add(10 * time.Hour)
	in := eventrules.Input{Op: eventrules.OpSummary, Channels: []string{"System"}, Time: &eventrules.TimeFilter{Last: "24h"}}
	o := exec(t, be, in, Options{})
	s := o.res.Summary
	if s == nil || s.Total != 9 || s.Bucket != eventrules.BucketHour || len(s.Buckets) != 9 {
		t.Fatalf("summary: %+v", s)
	}
	if s.Groups[0].Provider != "Svc" || s.Groups[0].Count != 6 || s.Groups[1].Provider != "Other" || s.Groups[1].ID != 200 || s.Groups[1].Count != 3 {
		t.Fatalf("groups: %+v", s.Groups)
	}
	if len(o.res.Events) != 0 || o.res.End.StoppedBy != eventrules.StopEnd || o.res.End.Read != 9 {
		t.Fatalf("end: %+v", o.res.End)
	}
	if _, err := eventrules.CheckResult(eventrules.Input{V: 2, Op: eventrules.OpSummary, Channels: []string{"System"}, Time: in.Time}, o.res, be.now); err != nil {
		t.Fatal(err)
	}
	// 30 days are counted by the day.
	in.Time = &eventrules.TimeFilter{Last: "30d"}
	o = exec(t, be, in, Options{})
	if o.res.Summary.Bucket != eventrules.BucketDay || len(o.res.Summary.Buckets) != 1 {
		t.Fatalf("daily: %+v", o.res.Summary)
	}
}

func TestSummaryStopsAtItsTimeAndSaysHowFarBackItCounted(t *testing.T) {
	be := newBackend()
	be.logs["System"] = &fakeLog{events: twoProviders("System", 90), info: LogInfo{Known: true, Created: t0, Oldest: 1}}
	be.now = t0.Add(100 * time.Hour)
	be.slow = 20 * time.Millisecond
	in := eventrules.Input{Op: eventrules.OpSummary, Channels: []string{"System"}, Time: &eventrules.TimeFilter{Last: "7d"}}
	o := exec(t, be, in, Options{Deadline: 50 * time.Millisecond})
	if o.res.End.StoppedBy != eventrules.StopTime || o.res.End.SearchedBack == "" || o.res.End.Complete {
		t.Fatalf("end: %+v", o.res.End)
	}
}

func TestSecurityIsNotCountedWithoutPermission(t *testing.T) {
	be := newBackend()
	be.logs["Security"] = &fakeLog{events: twoProviders("Security", 3), info: LogInfo{Known: true, Created: t0, Oldest: 1}}
	in := eventrules.Input{Op: eventrules.OpSummary, Channels: []string{"Security"}, Time: &eventrules.TimeFilter{Last: "24h"}}
	o := exec(t, be, in, Options{})
	if len(o.res.Errors) != 1 || o.res.Errors[0].Code != eventrules.ErrCodeRefused || o.res.Summary != nil {
		t.Fatalf("refusal: %+v", o.res)
	}
}

func TestExportLinesAreHeldTo8KiBAndAPartFillsItsBytes(t *testing.T) {
	be := newBackend()
	be.logs["System"] = &fakeLog{events: fill("System", 6000, nil), info: LogInfo{Known: true, Created: t0, Oldest: 1}}
	o := exec(t, be, eventrules.Input{Op: eventrules.OpExport, Channels: []string{"System"}}, Options{})
	n := len(o.res.Events)
	if n < 1000 || n > eventrules.ExportEvents || o.res.End.StoppedBy != eventrules.StopBytes || o.res.End.Cursor.For("System").Record != int64(6000-n+1) {
		t.Fatalf("export: %d %+v", n, o.res.End)
	}
	for _, l := range o.lines {
		if len(l) > eventrules.ExportLineBytes {
			t.Fatalf("a line of %d bytes", len(l))
		}
	}
	// A huge value is cut to fit the line.
	be.logs["App"] = &fakeLog{events: []string{xmlEvent(1, "App", "Svc", 5, t0.Format("2006-01-02T15:04:05.000000000Z"),
		`<EventData><Data Name="Big">`+strings.Repeat("x", 20000)+`</Data></EventData>`)}, info: LogInfo{Known: true, Created: t0, Oldest: 1}}
	o = exec(t, be, eventrules.Input{Op: eventrules.OpExport, Channels: []string{"App"}}, Options{})
	if len(o.res.Events) != 1 || len(o.lines[1]) > eventrules.ExportLineBytes {
		t.Fatalf("cut: %d", len(o.lines[1]))
	}
}

func gunzipLines(t *testing.T, path string) [][]byte {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = f.Close() }()
	gz, err := gzip.NewReader(f)
	if err != nil {
		t.Fatal(err)
	}
	var out [][]byte
	sc := bufio.NewScanner(gz)
	sc.Buffer(nil, 1<<20)
	for sc.Scan() {
		out = append(out, append([]byte{}, sc.Bytes()...))
	}
	return out
}

func TestFileOfLinesHoldsEveryEventAndTheResultNamesIt(t *testing.T) {
	be := newBackend()
	be.free = 100 << 30
	be.logs["System"] = &fakeLog{events: fill("System", 250, nil), info: LogInfo{Known: true, Created: t0, Oldest: 1}}
	dir := t.TempDir()
	o := exec(t, be, eventrules.Input{Op: eventrules.OpFile, Format: eventrules.FileJSONL, Channels: []string{"System"}}, Options{FilesDir: dir})
	if len(o.res.Files) != 1 || o.res.Files[0].Kind != eventrules.FileJSONL || o.res.Files[0].Count != 250 || len(o.res.Events) != 0 {
		t.Fatalf("result: %+v", o.res.Files)
	}
	f := o.res.Files[0]
	lines := gunzipLines(t, filepath.Join(dir, f.Name))
	if len(lines) != 250 {
		t.Fatalf("%d lines in the file", len(lines))
	}
	sum, n, err := fileSHA256(filepath.Join(dir, f.Name))
	if err != nil || sum != f.SHA256 || n != f.Size {
		t.Fatalf("size or hash differ: %v %s %d", err, sum, n)
	}
	// What the server will check line by line decodes as events.
	var e eventrules.Event
	if err := json.Unmarshal(lines[0], &e); err != nil || e.Record != 250 {
		t.Fatalf("first line: %v %+v", err, e)
	}
	if _, err := eventrules.CheckResult(eventrules.Input{V: 2, Op: eventrules.OpFile, Format: eventrules.FileJSONL, Channels: []string{"System"}}, o.res, be.now); err != nil {
		t.Fatal(err)
	}
}

func TestFileOfLinesRefusedWithoutFreeSpace(t *testing.T) {
	be := newBackend()
	be.free = 10 << 20
	be.logs["System"] = &fakeLog{events: fill("System", 3, nil), info: LogInfo{Known: true, Created: t0, Oldest: 1}}
	o := exec(t, be, eventrules.Input{Op: eventrules.OpFile, Format: eventrules.FileJSONL, Channels: []string{"System"}}, Options{FilesDir: t.TempDir()})
	if len(o.res.Errors) != 1 || !strings.Contains(o.res.Errors[0].Message, "free space") || len(o.res.Files) != 0 {
		t.Fatalf("%+v", o.res)
	}
}

func TestEvtxIsSizedFirstExportedAndPackedWithItsMetadata(t *testing.T) {
	be := manageBackend(t)
	dir := t.TempDir()
	in := eventrules.Input{Op: eventrules.OpFile, Format: eventrules.FileEvtx, Channels: []string{"Application"}, Sensitive: true}
	o := exec(t, be, in, Options{FilesDir: dir})
	if len(o.res.Files) != 1 || o.res.Files[0].Kind != eventrules.FileEvtx || !strings.HasSuffix(o.res.Files[0].Name, ".zip") {
		t.Fatalf("%+v %v", o.res.Files, o.res.Errors)
	}
	zr, err := zip.OpenReader(filepath.Join(dir, o.res.Files[0].Name))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = zr.Close() }()
	var names []string
	for _, f := range zr.File {
		names = append(names, f.Name)
	}
	if len(names) != 2 || !strings.HasSuffix(names[0], ".evtx") && !strings.HasSuffix(names[1], ".evtx") {
		t.Fatalf("zip: %v", names)
	}
	if _, err := os.Stat(filepath.Join(dir, "evtx-work")); !os.IsNotExist(err) {
		t.Fatalf("the work folder stays: %v", err)
	}
	// Too little room: nothing is exported.
	be.exports = nil
	be.free = 500 << 20
	o = exec(t, be, in, Options{FilesDir: t.TempDir()})
	if len(o.res.Errors) != 1 || len(be.exports) != 0 || len(o.res.Files) != 0 {
		t.Fatalf("sized first: %+v %v", o.res.Errors, be.exports)
	}
	// A refusal by Windows is reported, not a file.
	be.free = 100 << 30
	be.exportErr = ErrDenied
	o = exec(t, be, in, Options{FilesDir: t.TempDir()})
	if len(o.res.Errors) != 1 || o.res.Errors[0].Code != eventrules.ErrCodeDenied || len(o.res.Files) != 0 {
		t.Fatalf("denied: %+v", o.res)
	}
}

func TestEvtxNeedsPermissionToSeeSensitiveData(t *testing.T) {
	err := eventrules.Input{V: 2, Op: eventrules.OpFile, Format: eventrules.FileEvtx, Channels: []string{"Application"}, Rules: 1}.Check()
	if err == nil {
		t.Fatal("an .evtx cannot be masked, so it needs sensitive")
	}
}

func TestClearHandsBackItsBackupPacked(t *testing.T) {
	be := manageBackend(t)
	dir := t.TempDir()
	o := exec(t, be, manageInput(eventrules.OpClear, "Application", nil), Options{FilesDir: dir})
	if o.res.Cleared == nil || !o.res.Cleared.Cleared || len(o.res.Files) != 1 || o.res.Files[0].Kind != eventrules.FileBackup {
		t.Fatalf("%+v %+v", o.res.Cleared, o.res.Files)
	}
	zr, err := zip.OpenReader(filepath.Join(dir, o.res.Files[0].Name))
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = zr.Close() }()
	rc, _ := zr.File[0].Open()
	b, _ := io.ReadAll(rc)
	_ = rc.Close()
	if string(b) != "backup of Application" || !strings.HasSuffix(zr.File[0].Name, ".evtx") {
		t.Fatalf("zip holds %q %q", zr.File[0].Name, b)
	}
	if _, err := eventrules.CheckResult(manageInput(eventrules.OpClear, "Application", nil), o.res, be.now); err != nil {
		t.Fatal(err)
	}
	// Without a folder for files the clear is as before: no file, no failure.
	be = manageBackend(t)
	o = exec(t, be, manageInput(eventrules.OpClear, "Application", nil), Options{})
	if !o.res.Cleared.Cleared || len(o.res.Files) != 0 || o.res.Cleared.Note != "" {
		t.Fatalf("%+v %+v", o.res.Cleared, o.res.Files)
	}
}

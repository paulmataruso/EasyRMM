package eventrules

import (
	"slices"
	"strings"
	"testing"
	"time"
)

func TestEveryPresetIsAValidQueryAndBuildsXPath(t *testing.T) {
	seen := map[string]bool{}
	for _, p := range Presets() {
		if seen[p.Key] || p.Name == "" || p.Description == "" || len(p.Channels) == 0 {
			t.Fatalf("preset %q is incomplete or repeated", p.Key)
		}
		seen[p.Key] = true
		in := Input{V: InputVersion, Op: OpQuery, Rules: Version, Channels: p.Channels, Providers: p.Providers, IDs: p.IDs, Levels: p.Levels, Time: p.Time, Sensitive: p.Sensitive}
		if err := in.Check(); err != nil {
			t.Fatalf("%s: %v", p.Key, err)
		}
		if in.Refusal() != "" {
			t.Fatalf("%s: refused for a caller who may see Security: %s", p.Key, in.Refusal())
		}
		for _, c := range p.Channels {
			if _, err := BuildQuery(in, c, QueryOptions{Now: time.Now()}); err != nil {
				t.Fatalf("%s: %v", p.Key, err)
			}
		}
		if got, _ := PresetByKey(p.Key); got.Name != p.Name {
			t.Fatalf("PresetByKey(%s)", p.Key)
		}
	}
	// Only the Security preset needs permission.
	for _, p := range Presets() {
		sec := false
		for _, c := range p.Channels {
			sec = sec || IsSecurity(c)
		}
		if sec != p.Sensitive {
			t.Fatalf("%s: Sensitive %v but Security %v", p.Key, p.Sensitive, sec)
		}
	}
}

func TestSummaryBucketsByHourUpToAWeekAndByDayUpToNinety(t *testing.T) {
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	for _, c := range []struct {
		t    *TimeFilter
		want string
		bad  bool
	}{
		{&TimeFilter{Last: "24h"}, BucketHour, false},
		{&TimeFilter{Last: "7d"}, BucketHour, false},
		{&TimeFilter{Last: "30d"}, BucketDay, false},
		{&TimeFilter{From: "2026-11-01T00:00:00Z"}, BucketDay, false},
		{&TimeFilter{From: "2026-11-30T00:00:00Z", To: "2026-12-01T00:00:00Z"}, BucketHour, false},
		{&TimeFilter{From: "2026-01-01T00:00:00Z"}, "", true},
		{&TimeFilter{To: "2026-12-01T00:00:00Z"}, "", true},
		{nil, "", true},
	} {
		got, err := SummaryBucket(c.t, now)
		if (err != nil) != c.bad || got != c.want {
			t.Fatalf("%+v: %q %v", c.t, got, err)
		}
	}
}

func TestVersionTwoReadsAreCheckedAndNeedVersionTwo(t *testing.T) {
	week := &TimeFilter{Last: "7d"}
	ok := []Input{
		{V: 2, Op: OpSummary, Channels: []string{"System"}, Time: week, IDs: []IDRange{{From: 41}}},
		{V: 2, Op: OpArchives},
		{V: 2, Op: OpExport, Channels: []string{"System"}, Text: "disk"},
		{V: 2, Op: OpFile, Format: FileJSONL, Channels: []string{"System", "Application"}, Time: week},
		{V: 2, Op: OpFile, Format: FileEvtx, Channels: []string{"System"}, Sensitive: true},
	}
	for _, in := range ok {
		in.Rules = Version
		if err := in.Check(); err != nil {
			t.Fatalf("%s: %v", in.Op, err)
		}
	}
	bad := map[string]Input{
		"version 1 summary":     {V: 1, Op: OpSummary, Channels: []string{"System"}, Time: week},
		"version 2 query":       {V: 2, Op: OpQuery, Channels: []string{"System"}},
		"summary with text":     {V: 2, Op: OpSummary, Channels: []string{"System"}, Time: week, Text: "x"},
		"summary with cursor":   {V: 2, Op: OpSummary, Channels: []string{"System"}, Time: week, Cursor: &Cursor{}},
		"summary without range": {V: 2, Op: OpSummary, Channels: []string{"System"}},
		"summary of a year":     {V: 2, Op: OpSummary, Channels: []string{"System"}, Time: &TimeFilter{From: "2025-01-01T00:00:00Z"}},
		"archives with channel": {V: 2, Op: OpArchives, Channels: []string{"System"}},
		"archives with filter":  {V: 2, Op: OpArchives, Levels: []int{2}},
		"file without format":   {V: 2, Op: OpFile, Channels: []string{"System"}},
		"evtx two logs":         {V: 2, Op: OpFile, Format: FileEvtx, Channels: []string{"System", "Application"}, Sensitive: true},
		"evtx unmasked":         {V: 2, Op: OpFile, Format: FileEvtx, Channels: []string{"System"}},
		"evtx with text":        {V: 2, Op: OpFile, Format: FileEvtx, Channels: []string{"System"}, Sensitive: true, Text: "x"},
		"format on a query":     {V: 1, Op: OpQuery, Channels: []string{"System"}, Format: FileJSONL},
	}
	for name, in := range bad {
		in.Rules = Version
		if err := in.Check(); err == nil {
			t.Fatalf("%s was accepted", name)
		}
	}
}

func TestArchiveNames(t *testing.T) {
	for name, ch := range map[string]string{
		"Archive-Security-2026-11-21-08-10-00-123":                           "Security",
		"Archive-Microsoft-Windows-Foo%4Operational-2026-11-21-08-10-00-001": "Microsoft-Windows-Foo/Operational",
		"archive-system-2026-11-21-08-10-00-123":                             "system",
	} {
		if got, ok := ArchiveChannel(name); !ok || got != ch || !ValidArchiveName(name) {
			t.Fatalf("%s: %q %v", name, got, ok)
		}
	}
	for _, name := range []string{"Security", "Archive-Security", "Archive-Security-2026-11-21", `Archive-..\x-2026-11-21-08-10-00-123`,
		"Archive-a/b-2026-11-21-08-10-00-123", "C:Archive-x-2026-11-21-08-10-00-123", "Archive-x-2026-11-21-08-10-00-123.evtx"} {
		if ValidArchiveName(name) {
			t.Fatalf("%q was accepted", name)
		}
	}
	if !IsSecurity("Archive-Security-2026-11-21-08-10-00-123") || IsSecurity("Archive-System-2026-11-21-08-10-00-123") {
		t.Fatal("an archive belongs to the channel its name gives")
	}
}

func slice2Result(op string, lines ...string) *Result {
	var raw [][]byte
	raw = append(raw, []byte(`{"t":"begin","v":1,"op":"`+op+`","rules":1,"agentVersion":"x","clock":"2026-12-01T12:00:00Z"}`))
	for _, l := range lines {
		raw = append(raw, []byte(l))
	}
	raw = append(raw, []byte(`{"t":"end","complete":true,"returned":0,"read":0,"stoppedBy":"end"}`))
	res, err := ParseLines(raw)
	if err != nil {
		panic(err)
	}
	return res
}

func TestCheckResultOfTheNewOperations(t *testing.T) {
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)
	arch := `{"t":"archive","name":"Archive-Security-2026-11-21-08-10-00-123","channel":"Security","size":1,"modified":"2026-11-21T08:10:00Z"}`
	res := slice2Result(OpArchives, arch, `{"t":"archive","name":"Archive-System-2026-11-21-08-10-00-123","channel":"System","size":1,"modified":"2026-11-21T08:10:00Z"}`)
	if _, err := CheckResult(Input{V: 2, Op: OpArchives}, res, now); err != nil || len(res.Archives) != 1 || res.Archives[0].Channel != "System" {
		t.Fatalf("the server drops Security archives for a caller without permission: %v %+v", err, res.Archives)
	}
	res = slice2Result(OpArchives, `{"t":"archive","name":"..\\evil","channel":"x","size":1,"modified":"x"}`)
	if _, err := CheckResult(Input{V: 2, Op: OpArchives}, res, now); err == nil {
		t.Fatal("a name that is not an archive's")
	}
	file := `{"t":"file","kind":"jsonl","name":"a.jsonl.gz","size":5,"sha256":"` + strings.Repeat("a", 64) + `","count":3}`
	res = slice2Result(OpFile, file)
	if _, err := CheckResult(Input{V: 2, Op: OpFile, Format: FileJSONL, Channels: []string{"System"}}, res, now); err != nil {
		t.Fatal(err)
	}
	if _, err := CheckResult(Input{V: 2, Op: OpFile, Format: FileEvtx, Channels: []string{"System"}, Sensitive: true}, slice2Result(OpFile, file), now); err == nil {
		t.Fatal("a file of the wrong kind")
	}
	if _, err := CheckResult(Input{V: 1, Op: OpQuery, Channels: []string{"System"}}, slice2Result(OpQuery, file), now); err == nil {
		t.Fatal("a query names no file")
	}
	bad := strings.Replace(file, `"a.jsonl.gz"`, `"..\\a"`, 1)
	if _, err := CheckResult(Input{V: 2, Op: OpFile, Format: FileJSONL, Channels: []string{"System"}}, slice2Result(OpFile, bad), now); err == nil {
		t.Fatal("a file name with a path")
	}
	sum := `{"t":"summary","bucket":"day","total":0,"groups":[],"buckets":[]}`
	in := Input{V: 2, Op: OpSummary, Channels: []string{"System"}, Time: &TimeFilter{Last: "24h"}}
	if _, err := CheckResult(in, slice2Result(OpSummary, sum), now); err == nil {
		t.Fatal("the buckets are not the range's")
	}
	if _, err := CheckResult(in, slice2Result(OpSummary, strings.Replace(sum, "day", "hour", 1)), now); err != nil {
		t.Fatal(err)
	}
	// Lines survive a round trip through the stored form.
	back := slice2Result(OpSummary, strings.Replace(sum, "day", "hour", 1), file)
	if lines, err := back.Lines(); err != nil || len(lines) != 4 {
		t.Fatalf("%v %d", err, len(lines))
	}
}

func TestHyperVPreset(t *testing.T) {
	p, ok := PresetByKey("hyperv-vm-problems")
	if !ok || p.Name != "Hyper-V virtual machine problems" || p.Sensitive {
		t.Fatalf("%+v", p)
	}
	if !slices.Equal(p.Channels, []string{"Microsoft-Windows-Hyper-V-VMMS-Admin", "Microsoft-Windows-Hyper-V-Worker-Admin"}) ||
		!slices.Equal(p.Levels, []int{1, 2, 3}) || p.Time == nil || p.Time.Last != "7d" {
		t.Fatalf("%+v", p)
	}
}

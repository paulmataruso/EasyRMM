package eventrules

import (
	"encoding/json"
	"strings"
	"testing"
)

var sys = []string{"System"}

func q(mut func(*Input)) Input {
	in := Input{V: InputVersion, Op: OpQuery, Rules: 1, Channels: append([]string{}, sys...)}
	if mut != nil {
		mut(&in)
	}
	return in
}

// TestInputCheckEachRule: every rule an input is held to, one at a time, with the reason it gives.
func TestInputCheckEachRule(t *testing.T) {
	manyIDs := make([]IDRange, MaxIDs+1)
	manyProviders := make([]string, MaxProviders+1)
	for i := range manyProviders {
		manyProviders[i] = "P"
	}
	for _, tc := range []struct {
		name string
		in   Input
		want string // "" means the input passes
	}{
		{"a plain query", q(nil), ""},
		{"a query with every filter", q(func(in *Input) {
			in.Levels = []int{0, 1, 2, 3, 4, 5}
			in.IDs = []IDRange{{From: 4624}, {From: 1, To: 9}}
			in.ExcludeIDs = []IDRange{{From: 7}}
			in.Providers = []string{"Microsoft-Windows-Kernel-Power"}
			in.Tasks = []int{0, 65535}
			in.Keywords = "9223372036854775808"
			in.Time = &TimeFilter{From: "2026-01-01T00:00:00Z", To: "2026-01-02T00:00:00Z"}
			in.Text = "disk"
			in.Cursor = &Cursor{Channels: []ChannelCursor{{Channel: "System", Record: 5}}}
		}), ""},
		{"the channel list", Input{V: InputVersion, Op: OpChannels}, ""},
		{"an event", Input{V: InputVersion, Op: OpEvent, Channels: sys, Record: 3}, ""},
		{"a provider", Input{V: InputVersion, Op: OpProvider, Provider: "Microsoft-Windows-Kernel-Power"}, ""},

		{"a version that is not known", q(func(in *Input) { in.V = 9 }), "version 9"},
		{"an operation that is not known", Input{V: InputVersion, Op: "frobnicate"}, "operation"},
		{"filters on a channel list", Input{V: InputVersion, Op: OpChannels, Levels: []int{1}}, "filters are for a query"},
		{"a record on a query", q(func(in *Input) { in.Record = 4 }), "only an event read names a record"},
		{"a provider on a query", q(func(in *Input) { in.Provider = "P" }), "only a provider read names a provider"},
		{"a channel on a channel list", Input{V: InputVersion, Op: OpChannels, Channels: sys}, "names no channel"},
		{"a channel on a provider read", Input{V: InputVersion, Op: OpProvider, Provider: "P", Channels: sys}, "names no channel"},
		{"a provider with no name", Input{V: InputVersion, Op: OpProvider}, "a provider's name"},
		{"a provider with a long name", Input{V: InputVersion, Op: OpProvider, Provider: strings.Repeat("p", MaxProviderName+1)}, "a provider's name"},
		{"a provider whose name has a NUL", Input{V: InputVersion, Op: OpProvider, Provider: "a\x00b"}, "a provider's name"},
		{"an event with no record", Input{V: InputVersion, Op: OpEvent, Channels: sys}, "one channel and a record"},
		{"an event in two channels", Input{V: InputVersion, Op: OpEvent, Channels: []string{"System", "Application"}, Record: 1}, "one channel and a record"},
		{"a channel that is not valid", q(func(in *Input) { in.Channels = []string{"a|b"} }), "eventrules"},
		{"a channel named twice", q(func(in *Input) { in.Channels = []string{"System", "SYSTEM"} }), "twice"},
		{"a level out of range", q(func(in *Input) { in.Levels = []int{6} }), "level"},
		{"a negative level", q(func(in *Input) { in.Levels = []int{-1} }), "level"},
		{"too many levels", q(func(in *Input) { in.Levels = []int{1, 2, 3, 4, 5, 0, 1} }), "six levels"},
		{"too many IDs", q(func(in *Input) { in.IDs = manyIDs }), "event IDs"},
		{"too many IDs to exclude", q(func(in *Input) { in.ExcludeIDs = manyIDs }), "event IDs"},
		{"an ID out of range", q(func(in *Input) { in.IDs = []IDRange{{From: MaxEventID + 1}} }), "event ID"},
		{"a range that runs down", q(func(in *Input) { in.ExcludeIDs = []IDRange{{From: 9, To: 3}} }), "event ID"},
		{"a negative ID", q(func(in *Input) { in.IDs = []IDRange{{From: -1}} }), "event ID"},
		{"too many providers", q(func(in *Input) { in.Providers = manyProviders }), "providers"},
		{"an empty provider", q(func(in *Input) { in.Providers = []string{""} }), "a provider's name"},
		{"a provider with both quotes", q(func(in *Input) { in.Providers = []string{`a'b"c`} }), "both kinds of quote"},
		{"a task with no provider", q(func(in *Input) { in.Tasks = []int{1} }), "exactly one provider"},
		{"a task with two providers", q(func(in *Input) { in.Tasks = []int{1}; in.Providers = []string{"A", "B"} }), "exactly one provider"},
		{"too many tasks", q(func(in *Input) { in.Providers = []string{"A"}; in.Tasks = make([]int, MaxTasks+1) }), "task categories"},
		{"a task out of range", q(func(in *Input) { in.Providers = []string{"A"}; in.Tasks = []int{70000} }), "task category"},
		{"a keyword mask that is not a number", q(func(in *Input) { in.Keywords = "0x10" }), "not a number"},
		{"a time range that is not known", q(func(in *Input) { in.Time = &TimeFilter{Last: "2h"} }), "not known"},
		{"a relative range with a start", q(func(in *Input) { in.Time = &TimeFilter{Last: "1h", From: "2026-01-01T00:00:00Z"} }), "not both"},
		{"a relative range with an end", q(func(in *Input) { in.Time = &TimeFilter{Last: "1h", To: "2026-01-01T00:00:00Z"} }), "not both"},
		{"a start that is not a time", q(func(in *Input) { in.Time = &TimeFilter{From: "yesterday"} }), "start"},
		{"an end that is not a time", q(func(in *Input) { in.Time = &TimeFilter{To: "tomorrow"} }), "end"},
		{"an end before the start", q(func(in *Input) {
			in.Time = &TimeFilter{From: "2026-01-02T00:00:00Z", To: "2026-01-01T00:00:00Z"}
		}), "before it starts"},
		{"text that is too long", q(func(in *Input) { in.Text = strings.Repeat("x", MaxText+1) }), "the text"},
		{"text with a NUL", q(func(in *Input) { in.Text = "a\x00" }), "the text"},
		{"a cursor naming too many channels", q(func(in *Input) { in.Cursor = &Cursor{Channels: make([]ChannelCursor, MaxChannelsQueried+1)} }), "too many channels"},
		{"a cursor naming a bad channel", q(func(in *Input) { in.Cursor = &Cursor{Channels: []ChannelCursor{{Channel: "a|b"}}} }), "cursor"},
		{"a cursor with a negative record", q(func(in *Input) { in.Cursor = &Cursor{Channels: []ChannelCursor{{Channel: "System", Record: -1}}} }), "cursor"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			err := tc.in.Check()
			switch {
			case tc.want == "" && err != nil:
				t.Errorf("refused: %v", err)
			case tc.want != "" && (err == nil || !strings.Contains(err.Error(), tc.want)):
				t.Errorf("got %v, want a refusal that says %q", err, tc.want)
			}
		})
	}
}

// TestResultLinesRoundTrip: a result with every kind of line writes and reads back the same, and each kind is
// decoded as strictly as the others.
func TestResultLinesRoundTrip(t *testing.T) {
	count := int64(4)
	res := &Result{
		Begin:    Begin{T: LineBegin, V: 1, Op: OpQuery, Rules: 1, AgentVersion: "1.2.3", Clock: "2026-11-26T10:05:00Z"},
		Crash:    &Crash{T: LineCrash, Value: 2, Set: true},
		Channels: []ChannelInfo{{T: LineChannel, Name: "System", Type: "admin", Enabled: true, Count: &count}},
		Pos:      []Pos{{T: LinePos, Channel: "System", State: StateOK, Oldest: 1}},
		Provider: &ProviderLine{T: LineProvider, Name: "P", Levels: []MetaItem{{Name: "Error", Value: 2, Display: "Error"}}},
		Events:   []Event{{T: LineEvent, Channel: "System", Record: 5, Provider: "P", ID: 1, XML: "<Event/>"}},
		Errors:   []ErrorLine{{T: LineError, Code: ErrCodeNotFound, Channel: "Gone", Message: "no"}},
		End:      &End{T: LineEnd, Complete: true, Returned: 1, Read: 1, StoppedBy: StopEnd},
	}
	raw, err := res.Lines()
	if err != nil || len(raw) != 8 {
		t.Fatalf("lines: %d, %v", len(raw), err)
	}
	var lines [][]byte
	for _, l := range raw {
		lines = append(lines, l)
	}
	back, err := ParseLines(lines)
	if err != nil {
		t.Fatal(err)
	}
	again, err := back.Lines()
	if err != nil || len(again) != len(raw) {
		t.Fatalf("again: %d, %v", len(again), err)
	}
	for i := range raw {
		if string(raw[i]) != string(again[i]) {
			t.Errorf("line %d changed:\n %s\n %s", i, raw[i], again[i])
		}
	}
	if back.Crash == nil || back.Provider == nil || len(back.Channels) != 1 || len(back.Pos) != 1 || len(back.Events) != 1 || len(back.Errors) != 1 || back.End == nil {
		t.Errorf("a line was lost: %+v", back)
	}

	// Each kind refuses a field it does not know, and the begin line may not come twice.
	begin := string(raw[0])
	for kind, extra := range map[string]string{
		LineChannel:  `{"t":"channel","name":"S","type":"admin","enabled":true,"x":1}`,
		LineCrash:    `{"t":"crash","value":1,"set":true,"x":1}`,
		LinePos:      `{"t":"pos","channel":"S","state":"ok","x":1}`,
		LineEvent:    `{"t":"event","xml":"","x":1}`,
		LineProvider: `{"t":"provider","name":"P","x":1}`,
		LineError:    `{"t":"error","code":"c","message":"m","x":1}`,
		LineEnd:      `{"t":"end","x":1}`,
		LineBegin:    begin,
		"two docs":   `{"t":"end"} {"t":"end"}`,
	} {
		if _, err := ParseLines([][]byte{[]byte(begin), []byte(extra)}); err == nil {
			t.Errorf("%s: a line with something extra decodes", kind)
		}
	}
	if _, err := ParseLines([][]byte{[]byte(`{"t":"begin","v":1,"op":"query","rules":1,"agentVersion":"","clock":"","x":1}`)}); err == nil {
		t.Error("a begin line with a field it does not know decodes")
	}
}

func TestKeywordMasks(t *testing.T) {
	for _, v := range []uint64{0, 1, 0x8000000000000000, 0xffffffffffffffff} {
		s := FormatKeywords(v)
		if len(s) != 18 || !strings.HasPrefix(s, "0x") {
			t.Errorf("%d formats as %q", v, s)
		}
		if got, err := ParseKeywords(s); err != nil || got != v {
			t.Errorf("%q parses as %d, %v", s, got, err)
		}
		if got, err := ParseKeywords(strings.ToUpper(s)); err != nil || got != v {
			t.Errorf("%q parses as %d, %v", strings.ToUpper(s), got, err)
		}
	}
	for _, s := range []string{"", "0x", "zz", "0x1ffffffffffffffff"} {
		if _, err := ParseKeywords(s); err == nil {
			t.Errorf("%q parses", s)
		}
	}
	var in Input
	if _, ok := in.KeywordMask(); ok {
		t.Error("no filter has no mask")
	}
	in.Keywords = "255"
	if v, ok := in.KeywordMask(); !ok || v != 255 {
		t.Errorf("mask %d %v", v, ok)
	}
}

func TestXPathTextKeepsQuotesAndEscapesTheRest(t *testing.T) {
	for in, want := range map[string]string{
		`a'b"c`:  `a'b"c`,
		`<&>`:    `&lt;&amp;&gt;`,
		"a\tb\n": "a&#x9;b&#xA;",
	} {
		got, err := xpathText(in)
		if err != nil || got != want {
			t.Errorf("xpathText(%q) = %q, %v; want %q", in, got, err, want)
		}
	}
}

func TestInputJSONKeepsA64BitMaskExact(t *testing.T) {
	raw, _ := json.Marshal(Input{V: 1, Op: OpQuery, Channels: sys, Keywords: "18446744073709551615"})
	in, err := DecodeInput(raw)
	if err != nil {
		t.Fatal(err)
	}
	if v, ok := in.KeywordMask(); !ok || v != 1<<64-1 {
		t.Errorf("mask %d %v", v, ok)
	}
}

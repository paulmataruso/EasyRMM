package eventrules

import (
	"encoding/json"
	"testing"
	"time"
)

func TestModesAndFlagsAreTheThreeCombinationsWindowsAllows(t *testing.T) {
	for _, c := range []struct {
		ret, auto bool
		mode      string
		ok        bool
	}{{false, false, ModeOverwrite, true}, {true, true, ModeArchive, true}, {true, false, ModeKeep, true}, {false, true, ModeOverwrite, false}} {
		got, ok := ModeOf(c.ret, c.auto)
		if got != c.mode || ok != c.ok {
			t.Errorf("ModeOf(%v, %v) = %s, %v", c.ret, c.auto, got, ok)
		}
		if c.ok {
			if r, a := Flags(c.mode); r != c.ret || a != c.auto {
				t.Errorf("Flags(%s) = %v, %v", c.mode, r, a)
			}
		}
	}
}

func TestSettingChecksAndRounding(t *testing.T) {
	n := int64(5 << 20)
	odd := int64(1052672)
	if (Setting{}).Check() == nil || !(Setting{}).Empty() {
		t.Error("an empty setting")
	}
	if (Setting{MaxSize: &n}).Check() != nil || (Setting{Mode: ModeKeep}).Check() != nil {
		t.Error("a valid setting")
	}
	if (Setting{MaxSize: &odd}).Check() == nil || (Setting{MaxSize: &odd}).CheckFor(OpConfigure) == nil || (Setting{MaxSize: &odd}).CheckFor(OpUndo) != nil {
		t.Error("only an undo may name a size that is not a step")
	}
	if (Setting{Mode: "x"}).Check() == nil {
		t.Error("an unknown mode")
	}
	if RoundSize(1) != LogSizeStep || RoundSize(LogSizeStep) != LogSizeStep || RoundSize(LogSizeStep+1) != 2*LogSizeStep {
		t.Error("RoundSize")
	}
}

func TestChangeAndClearedLinesRoundTripAndAreChecked(t *testing.T) {
	begin := func(op string) Begin {
		return Begin{T: LineBegin, V: ResultVersion, Op: op, Rules: Version, Clock: "2026-12-03T10:00:00Z"}
	}
	change := Change{T: LineChange, Channel: "Application", Applied: true, Before: ChannelState{Enabled: true, MaxSize: 1 << 20, Mode: ModeOverwrite}, After: ChannelState{Enabled: true, MaxSize: 2 << 20, Mode: ModeArchive},
		Crash: &Crash{T: LineCrash, Value: 1, Set: true}}
	cleared := Cleared{T: LineCleared, Channel: "Application", CountBefore: 3, Cleared: true, Backup: "b.evtx", BackupSHA256: "00"}
	end := End{T: LineEnd, Complete: true, StoppedBy: StopEnd}
	enc := func(vs ...any) [][]byte {
		var out [][]byte
		for _, v := range vs {
			b, _ := json.Marshal(v)
			out = append(out, b)
		}
		return out
	}
	now := time.Now()
	in := func(op string, ch string) Input {
		return Input{V: ManageVersion, Op: op, Rules: Version, Channels: []string{ch}, Setting: &Setting{Mode: ModeArchive}}
	}

	res, err := ParseLines(enc(begin(OpConfigure), change, end))
	if err != nil || res.Change == nil || res.Change.After.Mode != ModeArchive || res.Cleared != nil {
		t.Fatalf("%+v %v", res, err)
	}
	lines, err := res.Lines()
	if err != nil || len(lines) != 3 {
		t.Fatalf("%d lines, %v", len(lines), err)
	}
	for _, op := range []string{OpConfigure, OpUndo} {
		r, err := ParseLines(enc(begin(op), change, end))
		if err != nil {
			t.Fatal(err)
		}
		if _, err := CheckResult(in(op, "application"), r, now); err != nil {
			t.Errorf("%s: %v", op, err)
		}
	}
	if _, err := CheckResult(in(OpConfigure, "System"), res, now); err == nil {
		t.Error("a report for another channel")
	}
	// A configure's result is not a clear's.
	clr := in(OpClear, "Application")
	clr.Setting = nil
	if _, err := CheckResult(clr, res, now); err == nil {
		t.Error("a change line in a clear's result")
	}

	res, err = ParseLines(enc(begin(OpClear), cleared, end))
	if err != nil || res.Cleared == nil || res.Cleared.Backup != "b.evtx" {
		t.Fatalf("%+v %v", res, err)
	}
	if lines, err := res.Lines(); err != nil || len(lines) != 3 {
		t.Fatalf("%d lines, %v", len(lines), err)
	}
	if _, err := CheckResult(clr, res, now); err != nil {
		t.Errorf("a clear: %v", err)
	}
	if _, err := CheckResult(in(OpConfigure, "Application"), res, now); err == nil {
		t.Error("a cleared line in a configure's result")
	}
	other := *res.Cleared
	other.Channel = "System"
	res.Cleared = &other
	if _, err := CheckResult(clr, res, now); err == nil {
		t.Error("a clear of another channel")
	}
	// Lines that carry events or channels are not a change's.
	res.Channels = []ChannelInfo{{T: LineChannel, Name: "x"}}
	res.Cleared = &cleared
	if _, err := CheckResult(clr, res, now); err == nil {
		t.Error("a change that lists channels")
	}
}

func TestAChangeIsNotRefusedAsTheSecurityLogAndNeedsVersionTwo(t *testing.T) {
	in := Input{V: ManageVersion, Op: OpClear, Rules: Version, Channels: []string{"Security"}}
	if in.Check() != nil || in.Refusal() != "" {
		t.Error("the server decides who may change the Security log, and the input carries no sensitive flag")
	}
	in.V = InputVersion
	if in.Check() == nil {
		t.Error("a clear at version 1")
	}
	q := Input{V: InputVersion, Op: OpQuery, Channels: []string{"System"}, Setting: &Setting{Mode: ModeKeep}}
	if q.Check() == nil {
		t.Error("a setting on a query")
	}
	q.Setting, q.Confirmed = nil, true
	if q.Check() == nil {
		t.Error("confirmed on a query")
	}
}

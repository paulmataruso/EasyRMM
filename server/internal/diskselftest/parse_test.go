package diskselftest

import (
	"os"
	"strings"
	"testing"
)

func TestParseChkdskReal(t *testing.T) {
	b, err := os.ReadFile("testdata/chkdsk-scan-win11-clean.txt")
	if err != nil {
		t.Fatal(err)
	}
	r := ParseChkdsk(string(b))
	if r.Outcome != OutcomeClean || r.BadSectorsKB != 0 || !strings.Contains(r.Verdict, "found no problems") {
		t.Errorf("%+v", r)
	}
}

func TestParseChkdskProblems(t *testing.T) {
	for name, c := range map[string]struct {
		out  string
		want string
		bad  int64
	}{
		"found problems":  {"Windows has scanned the file system and found problems.\nPlease run chkdsk /spotfix.\n 0 KB in bad sectors.", OutcomeProblems, 0},
		"bad sectors":     {"Windows has scanned the file system and found no problems.\n   64 KB in bad sectors.", OutcomeProblems, 64},
		"no sentence":     {"The type of the file system is NTFS.", OutcomeUnknown, -1},
		"empty":           {"", OutcomeUnknown, -1},
		"clean no sector": {"Windows has scanned the file system and found no problems.", OutcomeClean, -1},
	} {
		if r := ParseChkdsk(c.out); r.Outcome != c.want || r.BadSectorsKB != c.bad {
			t.Errorf("%s: %+v", name, r)
		}
	}
}

// The script's memtest_result output: newest event first.
const memPass = "2026-12-01 09:14:03Z  event 1201\nThe Windows Memory Diagnostic tested the computer's memory and detected no errors.\n\n" +
	"2026-11-01 09:00:00Z  event 1202\nThe Windows Memory Diagnostic tested the computer's memory and detected memory errors.\n\n"

func TestParseMemTest(t *testing.T) {
	if r := ParseMemTest(memPass); r.Outcome != OutcomeClean || r.At != "2026-12-01 09:14:03Z" || strings.Contains(r.Message, "memory errors") {
		t.Errorf("newest passes: %+v", r)
	}
	fail := "2026-12-02 10:00:00Z  event 1202\nThe Windows Memory Diagnostic tested the computer's memory and detected memory errors.\n\n" + memPass
	if r := ParseMemTest(fail); r.Outcome != OutcomeProblems {
		t.Errorf("newest fails: %+v", r)
	}
	for _, out := range []string{"", "No Windows Memory Diagnostic result is in the System log.\n"} {
		if r := ParseMemTest(out); r.Outcome != OutcomeUnknown {
			t.Errorf("%q: %+v", out, r)
		}
	}
}

func TestDiagnosticFor(t *testing.T) {
	clean, _ := os.ReadFile("testdata/chkdsk-scan-win11-clean.txt")
	row, ok := diagnosticFor(ActionChkdsk, "C:", string(clean))
	if !ok || row.key != "chkdsk:C:" || row.state != stateHealthy || row.metric != nil {
		t.Errorf("%+v", row)
	}
	row, _ = diagnosticFor(ActionChkdsk, "D:", "Windows has scanned the file system and found problems.")
	if row.state != stateFailing || row.detail == "" {
		t.Errorf("%+v", row)
	}
	row, _ = diagnosticFor(ActionMemResult, "", memPass)
	if row.key != "memtest" || row.state != stateHealthy || row.metric == nil || *row.metric != 0 {
		t.Errorf("%+v", row)
	}
	row, _ = diagnosticFor(ActionMemResult, "", "2026-12-02 10:00:00Z  event 1202\nerrors")
	if row.state != stateFailing || row.metric == nil || *row.metric != 1 {
		t.Errorf("%+v", row)
	}
	row, _ = diagnosticFor(ActionMemResult, "", "No Windows Memory Diagnostic result is in the System log.")
	if row.state != stateUnknown || row.metric != nil {
		t.Errorf("no result is not a pass: %+v", row)
	}
	for _, a := range []string{ActionMemTest, ActionMemCancel, ActionShort, ActionLog} {
		if _, ok := diagnosticFor(a, "", "x"); ok {
			t.Errorf("%s keeps nothing", a)
		}
	}
}

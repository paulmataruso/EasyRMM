package diskselftest

import (
	"regexp"
	"strconv"
	"strings"
)

// The outcome of a Windows diagnostic, read from the output of its run
// (ADR-0065, slice 7, amended 2026-12-04). The server reads the words the
// tools print; the script does not judge.
const (
	// OutcomeClean: the tool finished and found nothing.
	OutcomeClean = "clean"
	// OutcomeProblems: the tool finished and found a problem.
	OutcomeProblems = "problems"
	// OutcomeUnknown: the output has no verdict this server knows.
	OutcomeUnknown = "unknown"
)

// ChkdskResult is what one `chkdsk /scan` run said.
type ChkdskResult struct {
	Outcome string
	// BadSectorsKB is the "KB in bad sectors" line; -1 when absent.
	BadSectorsKB int64
	// Verdict is the tool's own sentence.
	Verdict string
}

var (
	// "Windows has scanned the file system and found no problems." is the
	// sentence chkdsk /scan ends with when the volume is clean (read on
	// Windows 11, see testdata). Its sentence for a volume with errors says
	// "found problems" and asks for a fix (/spotfix or /f); that sentence and
	// the older "errors found" are taken from Microsoft's documentation, not
	// from a failing volume.
	chkdskClean    = regexp.MustCompile(`(?i)found no problems`)
	chkdskProblems = regexp.MustCompile(`(?i)found problems|errors found|found corruption|found errors|chkdsk /(?:spotfix|f)\b|corruption was found`)
	chkdskVerdict  = regexp.MustCompile(`(?im)^.*(?:scanned the file system|errors found|corruption).*$`)
	chkdskBad      = regexp.MustCompile(`(?m)^\s*([0-9]+)\s+KB in bad sectors`)
)

// ParseChkdsk reads the output of `chkdsk <drive> /scan`. A scan with bad
// sectors is a problem even where the file system is consistent: the volume
// stands on failing hardware. Output with neither sentence is unknown, never
// clean.
func ParseChkdsk(out string) ChkdskResult {
	r := ChkdskResult{Outcome: OutcomeUnknown, BadSectorsKB: -1}
	if m := chkdskBad.FindStringSubmatch(out); m != nil {
		if n, err := strconv.ParseInt(m[1], 10, 64); err == nil {
			r.BadSectorsKB = n
		}
	}
	if m := chkdskVerdict.FindString(out); m != "" {
		r.Verdict = strings.TrimSpace(m)
	}
	switch {
	case chkdskProblems.MatchString(out):
		r.Outcome = OutcomeProblems
	case chkdskClean.MatchString(out):
		r.Outcome = OutcomeClean
	}
	if r.Outcome == OutcomeClean && r.BadSectorsKB > 0 {
		r.Outcome = OutcomeProblems
	}
	return r
}

// MemTestResult is the newest result the Windows Memory Diagnostic wrote.
type MemTestResult struct {
	Outcome string
	// At is the line's time, as the script printed it (UTC, "2006-01-02 15:04:05Z").
	At string
	// Message is the event's text.
	Message string
}

var memEvent = regexp.MustCompile(`(?m)^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\dZ)\s+event (\d+)\s*$`)

// ParseMemTest reads the output of the script's memtest_result action: the
// newest event first. Event 1201 is "tested the computer's memory and
// detected no errors", 1202 "detected memory errors" (the provider
// Microsoft-Windows-MemoryDiagnostics-Results; documented by Microsoft, not read
// on a computer that had run the test). The newest event decides.
func ParseMemTest(out string) MemTestResult {
	r := MemTestResult{Outcome: OutcomeUnknown}
	locs := memEvent.FindAllStringSubmatchIndex(out, -1)
	if len(locs) == 0 {
		return r
	}
	first := locs[0]
	r.At = out[first[2]:first[3]]
	id := out[first[4]:first[5]]
	end := len(out)
	if len(locs) > 1 {
		end = locs[1][0]
	}
	r.Message = strings.TrimSpace(out[first[1]:end])
	low := strings.ToLower(r.Message)
	switch {
	case id == "1202" || strings.Contains(low, "detected errors") || strings.Contains(low, "memory errors") || strings.Contains(low, "hardware problems"):
		r.Outcome = OutcomeProblems
	case id == "1201" || strings.Contains(low, "no errors"):
		r.Outcome = OutcomeClean
	}
	return r
}

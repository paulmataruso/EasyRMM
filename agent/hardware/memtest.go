package hardware

import (
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// The result of the Windows Memory Diagnostic (ADR-0065, slice 7, amended
// 2026-12-04). The test runs before Windows starts and writes its result to
// the System log when Windows is up again, so the agent reads that log with
// every hardware reading and the first reading after the restart reports it:
// nobody has to ask. Event 1201 says the test found no errors, 1202 that it
// found memory errors (Microsoft's documentation; not read on a computer that
// ran the test).

// The System log's query for the test's results, and how many are read: only
// the newest matters.
const (
	memTestQuery     = `*[System[Provider[@Name='Microsoft-Windows-MemoryDiagnostics-Results']]]`
	memTestMaxEvents = 8
)

// Event IDs of the result.
const (
	memTestNoErrors = 1201
	memTestErrors   = 1202
)

// memTestFrom turns events, newest first, into a report: the newest event with
// an ID that names a result. nil when there is none, so that a computer that
// never ran the test reports nothing.
func memTestFrom(events []wheaEvent) *agentproto.MemTestReport {
	for _, e := range events {
		if e.ID != memTestNoErrors && e.ID != memTestErrors {
			continue
		}
		var at *time.Time
		if !e.At.IsZero() {
			t := e.At.UTC()
			at = &t
		}
		return &agentproto.MemTestReport{Errors: e.ID == memTestErrors, At: at}
	}
	return nil
}

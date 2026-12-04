package diskselftest

import (
	"context"
	"encoding/json"
	"fmt"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/hardware"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
)

// The rows are hardware items of kind hardware.KindDiagnostic (migration
// 00182): one per volume scanned (key "chkdsk:C:") and one for the memory test
// (key "memtest"). The row is the computer's state: the console shows it with
// the other hardware, and a failed memory test is a hardware error, which the
// hardware_errors alert counts (its metric is 1 after a test that found errors,
// 0 after one that found none). The agent also reads the memory test from the
// System log on its own, after the restart; the newest of the two wins.

// Item states, as the hardware judge names them.
const (
	stateHealthy = "healthy"
	stateFailing = "failing"
	stateUnknown = "unknown"
)

// diagnosticRow is one row of KindDiagnostic.
type diagnosticRow struct {
	key, label, state, reason, detail string
	facts                             map[string]any
	metric                            *float64
}

// diagnosticFor reads a finished run's output into a row; ok is false for an
// action that keeps nothing (scheduling or canceling the memory test, a
// drive self-test).
func diagnosticFor(action, volume, stdout string) (row diagnosticRow, ok bool) {
	switch action {
	case ActionChkdsk:
		r := ParseChkdsk(stdout)
		row = diagnosticRow{key: "chkdsk:" + volume, label: "Volume scan " + volume, facts: map[string]any{"outcome": r.Outcome, "volume": volume}}
		if r.BadSectorsKB >= 0 {
			row.facts["badSectorsKB"] = r.BadSectorsKB
		}
		switch r.Outcome {
		case OutcomeClean:
			row.state = stateHealthy
		case OutcomeProblems:
			row.state = stateFailing
			row.detail = "The scan of " + volume + " found a problem."
			if r.BadSectorsKB > 0 {
				row.detail = fmt.Sprintf("The scan of %s found %d KB in bad sectors.", volume, r.BadSectorsKB)
			}
		default:
			row.state, row.reason = stateUnknown, "bad_answer"
			row.detail = "The scan's output has no verdict EasyRMM knows."
		}
		return row, true
	case ActionMemResult:
		r := ParseMemTest(stdout)
		row = diagnosticRow{key: "memtest", label: "Memory test", facts: map[string]any{"outcome": r.Outcome}}
		if r.At != "" {
			row.facts["at"] = r.At
		}
		zero, one := 0.0, 1.0
		switch r.Outcome {
		case OutcomeClean:
			row.state, row.metric = stateHealthy, &zero
		case OutcomeProblems:
			row.state, row.metric = stateFailing, &one
			row.detail = "The Windows Memory Diagnostic found memory errors."
		default:
			// No result in the log is not a pass.
			row.state, row.reason = stateUnknown, "no_result"
			row.detail = "No Windows Memory Diagnostic result is in the System log."
		}
		return row, true
	}
	return row, false
}

// recordDiagnostic keeps the outcome of a Windows diagnostic run, in the
// result's transaction.
func recordDiagnostic(ctx context.Context, tx pgx.Tx, r jobs.NativeResult) error {
	var p struct{ Action, Volume string }
	if err := json.Unmarshal(r.Payload, &p); err != nil {
		return nil //nolint:nilerr // a payload this server did not write keeps nothing; the run's own result stands
	}
	row, ok := diagnosticFor(p.Action, p.Volume, r.Stdout)
	if !ok {
		return nil
	}
	facts, err := json.Marshal(row.facts)
	if err != nil {
		return err
	}
	_, err = tx.Exec(ctx, `INSERT INTO device_hardware_items (device_id, kind, item_key, label, state, reason, detail, facts, metric, received_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, now())
		ON CONFLICT (device_id, kind, item_key) DO UPDATE SET label = EXCLUDED.label, state = EXCLUDED.state, reason = EXCLUDED.reason,
			detail = EXCLUDED.detail, facts = EXCLUDED.facts, metric = EXCLUDED.metric, received_at = EXCLUDED.received_at`,
		r.Device, hardware.KindDiagnostic, row.key, row.label, row.state, row.reason, row.detail, facts, row.metric)
	return err
}

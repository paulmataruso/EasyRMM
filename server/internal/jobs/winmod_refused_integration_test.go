//go:build integration

package jobs

import (
	"context"
	"fmt"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
)

// A module's hook that refuses a result for good (a *RefusedError) ends the run failed, with the reason and an audit
// row, leaves nothing of the result or of the other hooks' writes, and is answered as a recorded result, so the agent
// does not send it again. A repeat, and a run that was marked lost, get the same final answer.
func TestWinmodRefusedResultEndsFailedAndIsFinal(t *testing.T) {
	c := createFixtureNew(t)
	c.svc.OnWinmodResult(func(ctx context.Context, tx pgx.Tx, ev WinmodResultEvent) error {
		if ev.Action.Module != modules.HyperV {
			return nil
		}
		return &RefusedError{Reason: "the key is not of a kind"}
	})
	op := uuid.New()
	run, err := c.create(c.siteAdmin, op, "")
	if err != nil {
		t.Fatal(err)
	}
	before := c.state(op)
	line := hvLine(true, fmt.Sprintf(startedResult, op), "")
	c.complete(c.dev, run.RunID, line)
	if st := c.str(`SELECT status FROM job_runs WHERE id = $1`, run.RunID); st != StatusFailed {
		t.Errorf("run status %s", st)
	}
	if e := c.str(`SELECT error FROM job_runs WHERE id = $1`, run.RunID); !strings.Contains(e, "the key is not of a kind") {
		t.Errorf("run error %q", e)
	}
	if got := c.str(`SELECT details::text FROM audit_log WHERE action = 'winmod.hyperv.vm_create.result'`); !strings.Contains(got, "result_refused") {
		t.Errorf("audit row %s", got)
	}
	if c.count(`SELECT count(*) FROM winmod_run_results WHERE run_id = $1`, run.RunID) != 0 {
		t.Error("a refused result was kept")
	}
	if c.state(op) != before {
		t.Errorf("another hook's write stayed: %s", c.state(op))
	}
	req := agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: line}
	if err := c.svc.Result(c.ctx, c.dev, run.RunID, req); err != nil {
		t.Errorf("a repeat of a refused result: %v", err)
	}
	c.exec(`UPDATE job_runs SET status = 'lost' WHERE id = $1`, run.RunID)
	if err := c.svc.Result(c.ctx, c.dev, run.RunID, req); err != nil {
		t.Errorf("a refused result of a lost run: %v", err)
	}
	if st := c.str(`SELECT status FROM job_runs WHERE id = $1`, run.RunID); st != StatusFailed {
		t.Errorf("lost run status %s", st)
	}
}

package automation

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// resumeBatch is the most waiting runs one pass takes up.
const resumeBatch = 50

// claimed is a waiting run a server took up.
type claimed struct {
	exec     uuid.UUID
	workflow uuid.UUID
	event    []byte
	queue    []string
	seq      int
}

// Resume takes up the runs whose delay is over and continues them in the
// background. A run waiting in a delay is a row, not a timer, so a restart
// loses nothing. The claim locks the row and marks it running, so when
// several servers resume together each run continues on one of them.
func (e *Engine) Resume(ctx context.Context) (int, error) {
	var due []claimed
	err := e.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `WITH due AS (
				SELECT id FROM automation_executions WHERE state = 'waiting' AND resume_at <= $1
				ORDER BY resume_at LIMIT $2 FOR UPDATE SKIP LOCKED)
			UPDATE automation_executions x SET state = 'running', resume_at = NULL
			FROM due WHERE x.id = due.id
			RETURNING x.id, x.workflow_id, x.trigger_event, x.resume_queue, x.resume_seq`, e.now(), resumeBatch)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var c claimed
			var queue []byte
			if err := rows.Scan(&c.exec, &c.workflow, &c.event, &queue, &c.seq); err != nil {
				return err
			}
			if err := json.Unmarshal(queue, &c.queue); err != nil {
				return err
			}
			due = append(due, c)
		}
		return rows.Err()
	})
	if err != nil {
		return 0, err
	}
	for _, c := range due {
		e.wg.Add(1)
		go func() {
			defer e.wg.Done()
			e.resumeOne(e.baseCtx(), c)
		}()
	}
	return len(due), nil
}

func (e *Engine) resumeDue(ctx context.Context) {
	if _, err := e.Resume(ctx); err != nil && ctx.Err() == nil {
		e.log.Warn("automation: resuming waiting runs failed", "err", err)
	}
}

// resumeOne continues one claimed run. A workflow that was turned off or
// deleted while the run waited ends it as failed.
func (e *Engine) resumeOne(ctx context.Context, c claimed) {
	w, err := e.enabledWorkflow(ctx, c.workflow)
	if err == nil {
		var ev Event
		var step uuid.UUID
		if ev, err = eventFromRecord(c.event); err == nil {
			if step, err = e.waitingStep(ctx, c.exec); err == nil {
				if err = e.continueRun(ctx, c.exec, w, ev, &parked{queue: c.queue, seq: c.seq, step: step}); err != nil {
					e.log.Warn("automation: a resumed execution failed", "workflow", w.ID, "execution", c.exec, "err", err)
				}
				return
			}
		}
	}
	e.failWaiting(ctx, c.exec, err)
}

func (e *Engine) enabledWorkflow(ctx context.Context, id uuid.UUID) (*Workflow, error) {
	var w *Workflow
	sys := access.System("automation")
	err := e.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		var err error
		w, err = scanWorkflow(tx.QueryRow(ctx, `SELECT `+workflowColumns+` FROM automation_workflows WHERE id = $1`, id), sys)
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errors.New("the workflow was deleted while the run waited")
	}
	if err == nil && !w.Enabled {
		return nil, errors.New("the workflow was turned off while the run waited")
	}
	return w, err
}

func (e *Engine) waitingStep(ctx context.Context, exec uuid.UUID) (uuid.UUID, error) {
	var id uuid.UUID
	err := e.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id FROM automation_execution_steps WHERE execution_id = $1 AND state = 'waiting'`, exec).Scan(&id)
	})
	return id, err
}

// failWaiting ends a claimed run that cannot continue.
func (e *Engine) failWaiting(ctx context.Context, exec uuid.UUID, why error) {
	fin := context.WithoutCancel(ctx)
	err := e.db.InTx(fin, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(fin, `UPDATE automation_execution_steps SET state = 'failed', completed_at = $2, error = 'interrupted' WHERE execution_id = $1 AND state = 'waiting'`, exec, e.now()); err != nil {
			return err
		}
		_, err := tx.Exec(fin, `UPDATE automation_executions SET state = 'failed', completed_at = $2, error = $3 WHERE id = $1`, exec, e.now(), why.Error())
		return err
	})
	if err != nil {
		e.log.Error("automation: ending a waiting execution failed", "execution", exec, "err", err)
	}
}

// eventFromRecord rebuilds the event an execution stored.
func eventFromRecord(raw []byte) (Event, error) {
	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		return nil, err
	}
	str := func(k string) string { s, _ := m[k].(string); return s }
	id := func(k string) uuid.UUID { u, _ := uuid.Parse(str(k)); return u }
	org, dev := id("organizationId"), id("deviceId")
	switch kind := str("kind"); kind {
	case EventAlert:
		return AlertEvent{AlertID: id("alertId"), Device: dev, Org: org, AlertKind: str("alertKind"), Severity: str("severity"), AlertTitle: str("alertName")}, nil
	case EventSchedule:
		at, _ := time.Parse(time.RFC3339, str("scheduledFor"))
		return ScheduleEvent{Workflow: id("workflowId"), Org: org, At: at}, nil
	case EventManual:
		return ManualEvent{Workflow: id("workflowId"), Org: org, Device: dev, By: str("by")}, nil
	case EventDeviceOnline, EventDeviceOffline, EventDeviceAdded, EventDeviceRemoved:
		return DeviceEvent{Type: kind, Device: dev, Org: org}, nil
	default:
		return nil, errors.New("the run's event is not known")
	}
}

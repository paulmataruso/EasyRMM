package automation

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// ScriptRunner starts a library script on one device, as a job.
type ScriptRunner interface {
	RunScript(ctx context.Context, org, device, script uuid.UUID, args []string) (job uuid.UUID, err error)
}

// Mailer sends a notification e-mail through the mail server in force.
type Mailer interface {
	SendNotification(ctx context.Context, org uuid.UUID, to []string, subject, body string) error
}

// AlertSuppressor quiets an alert: it is acknowledged, so it stays on record
// but stops asking for attention.
type AlertSuppressor interface {
	Suppress(ctx context.Context, alert uuid.UUID) error
}

// Deps are the services the actions use. An action whose service is nil
// fails its step with a message saying so.
type Deps struct {
	Scripts ScriptRunner
	Mail    Mailer
	Alerts  AlertSuppressor
}

// DeviceFacts are what conditions know about a device.
type DeviceFacts struct {
	Name     string
	Platform string
	GroupID  *uuid.UUID
	Tags     []string
}

// Env is what a node sees while it runs.
type Env struct {
	Workflow *Workflow
	Event    Event
	Exec     uuid.UUID
	engine   *Engine
	facts    *DeviceFacts
}

// Device returns the event's device, loaded on first use. It fails for an
// event without a device, or one in another organization.
func (v *Env) Device(ctx context.Context) (*DeviceFacts, error) {
	if v.facts != nil {
		return v.facts, nil
	}
	id := v.Event.DeviceID()
	if id == uuid.Nil {
		return nil, errors.New("this run has no device")
	}
	f, err := v.engine.loadFacts(ctx, v.Workflow.OrganizationID, id)
	if err != nil {
		return nil, err
	}
	v.facts = f
	return f, nil
}

// ActionHandler runs one kind of action. Its output is recorded with the
// step.
type ActionHandler func(ctx context.Context, env *Env, cfg nodeConfig) (map[string]any, error)

// Engine matches events against workflows' triggers and walks the matching
// graphs, one node at a time (ADR-0093).
type Engine struct {
	db       *database.DB
	audit    *audit.Logger
	log      *slog.Logger
	deps     Deps
	handlers map[string]ActionHandler
	now      func() time.Time

	mu   sync.Mutex
	base context.Context
	wg   sync.WaitGroup
}

// NewEngine builds the engine.
func NewEngine(db *database.DB, auditLog *audit.Logger, deps Deps, log *slog.Logger) *Engine {
	e := &Engine{db: db, audit: auditLog, log: log, deps: deps, now: time.Now, base: context.Background()}
	e.handlers = map[string]ActionHandler{
		ActRunScript:     e.runScript,
		ActSendEmail:     e.sendEmail,
		ActSuppressAlert: e.suppressAlert,
		ActAddTag:        e.addTag,
		ActRemoveTag:     e.removeTag,
		ActMoveGroup:     e.moveGroup,
	}
	return e
}

func (e *Engine) baseCtx() context.Context {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.base
}

// Wait blocks until every execution started by Emit or RunManual finished.
func (e *Engine) Wait() { e.wg.Wait() }

// Emit tells the engine something happened. Matching workflows run in the
// background; Emit never blocks and never fails the caller.
func (e *Engine) Emit(ev Event) {
	e.wg.Add(1)
	go func() {
		defer e.wg.Done()
		if _, err := e.Handle(e.baseCtx(), ev); err != nil {
			e.log.Warn("automation: handling an event failed", "kind", ev.Kind(), "err", err)
		}
	}()
}

// Handle runs, one after another, every enabled workflow whose trigger
// matches ev, and returns the executions' ids.
func (e *Engine) Handle(ctx context.Context, ev Event) ([]uuid.UUID, error) {
	wfs, err := e.matching(ctx, ev)
	if err != nil {
		return nil, err
	}
	var ids []uuid.UUID
	for _, w := range wfs {
		id, err := e.Execute(ctx, w, ev)
		if id != uuid.Nil {
			ids = append(ids, id)
		}
		if err != nil {
			e.log.Warn("automation: an execution failed", "workflow", w.ID, "execution", id, "err", err)
		}
	}
	return ids, nil
}

// matching loads the enabled workflows ev may start.
func (e *Engine) matching(ctx context.Context, ev Event) ([]*Workflow, error) {
	var out []*Workflow
	sys := access.System("automation")
	err := e.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		q := `SELECT ` + workflowColumns + ` FROM automation_workflows WHERE enabled AND organization_id = $1`
		args := []any{ev.OrganizationID()}
		if t, ok := ev.(targeted); ok {
			q += ` AND id = $2`
			args = append(args, t.WorkflowID())
		}
		rows, err := tx.Query(ctx, q+` ORDER BY created_at, id`, args...)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			w, err := scanWorkflow(rows, sys)
			if err != nil {
				return err
			}
			if triggerMatches(w, ev) {
				out = append(out, w)
			}
		}
		return rows.Err()
	})
	return out, err
}

func triggerMatches(w *Workflow, ev Event) bool {
	t, ok := w.Graph.Trigger()
	if !ok {
		return false
	}
	c, err := t.config()
	if err != nil || c.Kind != ev.Kind() {
		return false
	}
	if ev.Kind() == EventAlert && c.AlertKind != "" {
		k, _ := ev.Fields()["alertKind"].(string)
		return k == c.AlertKind
	}
	return true
}

// Execute runs a workflow for ev to its end and records every step. It
// returns the execution's id; the error is why the execution failed, nil
// when it completed. An id of uuid.Nil means nothing ran: the same
// scheduled minute was already run, perhaps by another server.
func (e *Engine) Execute(ctx context.Context, w *Workflow, ev Event) (uuid.UUID, error) {
	id, err := e.begin(ctx, w, ev)
	if err != nil || id == uuid.Nil {
		return id, err
	}
	return id, e.run(ctx, id, w, ev)
}

// RunManual starts a workflow by hand and returns as soon as its execution
// is recorded; the rest happens in the background.
func (e *Engine) RunManual(ctx context.Context, c access.Caller, workflow, device uuid.UUID) (uuid.UUID, error) {
	svc := &Service{db: e.db, audit: e.audit, now: e.now}
	w, err := svc.Get(ctx, c, workflow)
	if err != nil {
		return uuid.Nil, err
	}
	if err := c.Require(rbac.PermAutomationManage, rbac.Org(w.OrganizationID)); err != nil {
		return uuid.Nil, err
	}
	if err := w.Graph.Validate(); err != nil {
		return uuid.Nil, err
	}
	if device != uuid.Nil {
		if _, err := e.loadFacts(ctx, w.OrganizationID, device); err != nil {
			return uuid.Nil, apperr.Invalid("deviceId", "That device does not exist in this organization.")
		}
	}
	ev := ManualEvent{Workflow: w.ID, Org: w.OrganizationID, Device: device, By: c.Actor.Label}
	id, err := e.begin(ctx, w, ev)
	if err != nil {
		return uuid.Nil, err
	}
	e.wg.Add(1)
	go func() {
		defer e.wg.Done()
		_ = e.run(e.baseCtx(), id, w, ev)
	}()
	return id, nil
}

// begin records a new execution.
func (e *Engine) begin(ctx context.Context, w *Workflow, ev Event) (uuid.UUID, error) {
	raw, err := json.Marshal(eventRecord(ev))
	if err != nil {
		return uuid.Nil, err
	}
	var id uuid.UUID
	err = e.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `INSERT INTO automation_executions (workflow_id, organization_id, trigger_event, started_at)
			VALUES ($1, $2, $3, $4) ON CONFLICT DO NOTHING RETURNING id`, w.ID, w.OrganizationID, raw, e.now()).Scan(&id)
		if errors.Is(err, pgx.ErrNoRows) {
			id = uuid.Nil
			return nil
		}
		return err
	})
	return id, err
}

// run walks the graph. Starting at the trigger, each node runs once: a
// condition follows the edges labeled with its answer, any other node
// follows all its edges. A failing node ends the execution, and the nodes
// not reached are recorded as skipped.
func (e *Engine) run(ctx context.Context, exec uuid.UUID, w *Workflow, ev Event) error {
	return e.continueRun(ctx, exec, w, ev, nil)
}

// continueRun walks the graph from the trigger, or from where a delay
// parked the run (resume). A run that parks again is left waiting.
func (e *Engine) continueRun(ctx context.Context, exec uuid.UUID, w *Workflow, ev Event, resume *parked) error {
	env := &Env{Workflow: w, Event: ev, Exec: exec, engine: e}
	g := &w.Graph
	failure, waiting := e.walk(ctx, env, g, resume)
	if waiting {
		return nil
	}
	// Finishing is recorded even when ctx ended.
	fin := context.WithoutCancel(ctx)
	if err := e.skipRest(fin, exec, g); err != nil && failure == nil {
		failure = err
	}
	state, msg := StateCompleted, ""
	if failure != nil {
		state, msg = StateFailed, failure.Error()
	}
	err := e.db.InTx(fin, database.System, func(tx pgx.Tx) error {
		if _, err := tx.Exec(fin, `UPDATE automation_executions SET state = $2, completed_at = $3, error = nullif($4, '') WHERE id = $1`,
			exec, state, e.now(), msg); err != nil {
			return err
		}
		outcome := audit.Success
		if failure != nil {
			outcome = audit.Failure
		}
		return e.audit.Write(fin, tx, audit.Event{
			Actor: audit.SystemActor("automation"), Action: "automation.execute", Outcome: outcome,
			OrganizationID: w.OrganizationID, DeviceID: ev.DeviceID(), TargetType: "automation", TargetID: w.ID.String(),
			Details: map[string]any{"name": w.Name, "execution": exec.String(), "trigger": ev.Kind(), "state": state, "error": msg},
		})
	})
	if err != nil {
		e.log.Error("automation: recording an execution's end failed", "execution", exec, "err", err)
	}
	return failure
}

// parked is where a run waiting in a delay picks up again.
type parked struct {
	queue []string
	seq   int
	step  uuid.UUID // the delay's step, still waiting
}

// walk runs the graph from the trigger, or from resume. It returns the
// failure that ended the run, or waiting when a delay parked it.
func (e *Engine) walk(ctx context.Context, env *Env, g *WorkflowGraph, resume *parked) (failure error, waiting bool) {
	queue := []string{}
	seen := map[string]bool{}
	seq := 0
	if resume == nil {
		trigger, ok := g.Trigger()
		if !ok {
			return errors.New("the workflow has no trigger"), false
		}
		queue = append(queue, trigger.ID)
	} else {
		queue, seq = resume.queue, resume.seq
		done, err := e.reached(ctx, env.Exec)
		if err != nil {
			return err, false
		}
		seen = done
		if err := e.finishStep(ctx, resume.step, nil, nil); err != nil {
			return err, false
		}
	}
	for len(queue) > 0 {
		id := queue[0]
		queue = queue[1:]
		if seen[id] {
			continue
		}
		seen[id] = true
		n, ok := g.node(id)
		if !ok {
			continue
		}
		seq++
		label, wait, err := e.step(ctx, env, n, seq)
		if err != nil {
			return fmt.Errorf("%s %q: %w", n.Type, n.ID, err), false
		}
		for _, edge := range g.out(id) {
			if n.Type == NodeCondition && edge.Label != label {
				continue
			}
			queue = append(queue, edge.Target)
		}
		if wait != nil {
			if err := e.park(ctx, env.Exec, *wait, queue, seq); err != nil {
				return err, false
			}
			return nil, true
		}
	}
	return nil, false
}

// reached lists the nodes of an execution that already have a step.
func (e *Engine) reached(ctx context.Context, exec uuid.UUID) (map[string]bool, error) {
	out := map[string]bool{}
	err := e.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT node_id FROM automation_execution_steps WHERE execution_id = $1`, exec)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id string
			if err := rows.Scan(&id); err != nil {
				return err
			}
			out[id] = true
		}
		return rows.Err()
	})
	return out, err
}

// park leaves a run waiting: when it is due, any server may take it up
// (Resume), so a restart loses nothing.
func (e *Engine) park(ctx context.Context, exec uuid.UUID, wait time.Duration, queue []string, seq int) error {
	raw, _ := json.Marshal(queue)
	return e.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE automation_executions SET state = 'waiting', resume_at = $2, resume_queue = $3, resume_seq = $4 WHERE id = $1`,
			exec, e.now().Add(wait), raw, seq)
		return err
	})
}

// step runs one node and records it. The label it returns is a condition's
// answer; wait is set by a delay, whose step stays waiting.
func (e *Engine) step(ctx context.Context, env *Env, n Node, seq int) (label string, wait *time.Duration, err error) {
	cfg, err := n.config()
	if err != nil {
		return "", nil, err
	}
	input := map[string]any{"kind": cfg.Kind}
	stepID, err := e.startStep(ctx, env.Exec, seq, n, input)
	if err != nil {
		return "", nil, err
	}
	var out map[string]any
	switch n.Type {
	case NodeTrigger:
		out = eventRecord(env.Event)
	case NodeCondition:
		var ok bool
		ok, out, err = e.evaluate(ctx, env, cfg)
		label = LabelFalse
		if ok {
			label = LabelTrue
		}
	case NodeAction:
		h := e.handlers[cfg.Kind]
		if h == nil {
			err = fmt.Errorf("unknown action %q", cfg.Kind)
			break
		}
		out, err = h(ctx, env, cfg)
	case NodeDelay:
		d := time.Duration(cfg.Minutes) * time.Minute
		out = map[string]any{"minutes": cfg.Minutes}
		if err = e.waitStep(ctx, stepID, out); err == nil {
			return "", &d, nil
		}
	default:
		err = fmt.Errorf("unknown node type %q", n.Type)
	}
	if ferr := e.finishStep(context.WithoutCancel(ctx), stepID, out, err); ferr != nil && err == nil {
		err = ferr
	}
	return label, nil, err
}

func (e *Engine) waitStep(ctx context.Context, id uuid.UUID, out map[string]any) error {
	raw, _ := json.Marshal(out)
	return e.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE automation_execution_steps SET state = 'waiting', output = $2 WHERE id = $1`, id, raw)
		return err
	})
}

func (e *Engine) startStep(ctx context.Context, exec uuid.UUID, seq int, n Node, input map[string]any) (uuid.UUID, error) {
	raw, _ := json.Marshal(input)
	var id uuid.UUID
	err := e.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `INSERT INTO automation_execution_steps (execution_id, seq, node_id, node_type, state, started_at, input)
			VALUES ($1, $2, $3, $4, 'running', $5, $6) RETURNING id`, exec, seq, n.ID, n.Type, e.now(), raw).Scan(&id)
	})
	return id, err
}

func (e *Engine) finishStep(ctx context.Context, id uuid.UUID, out map[string]any, stepErr error) error {
	state, msg := StateCompleted, ""
	if stepErr != nil {
		state, msg = StateFailed, stepErr.Error()
	}
	raw, _ := json.Marshal(out)
	if out == nil {
		raw = nil
	}
	return e.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `UPDATE automation_execution_steps SET state = $2, completed_at = $3, output = coalesce($4::jsonb, output), error = nullif($5, '') WHERE id = $1`,
			id, state, e.now(), raw, msg)
		return err
	})
}

// skipRest records the nodes the walk never reached.
func (e *Engine) skipRest(ctx context.Context, exec uuid.UUID, g *WorkflowGraph) error {
	return e.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var max int
		if err := tx.QueryRow(ctx, `SELECT coalesce(max(seq), 0) FROM automation_execution_steps WHERE execution_id = $1`, exec).Scan(&max); err != nil {
			return err
		}
		for _, n := range g.Nodes {
			tag, err := tx.Exec(ctx, `INSERT INTO automation_execution_steps (execution_id, seq, node_id, node_type, state)
				VALUES ($1, $2, $3, $4, 'skipped') ON CONFLICT (execution_id, node_id) DO NOTHING`, exec, max+1, n.ID, n.Type)
			if err != nil {
				return err
			}
			if tag.RowsAffected() > 0 {
				max++
			}
		}
		return nil
	})
}

// Sweep fails the executions still running well past the longest a graph
// can take (the server stopped under them).
func (e *Engine) Sweep(ctx context.Context) (int64, error) {
	var n int64
	err := e.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `WITH x AS (
				UPDATE automation_executions SET state = 'failed', completed_at = $2, error = 'interrupted: the server stopped while it ran'
				WHERE state = 'running' AND started_at < $1 RETURNING id),
			s AS (
				UPDATE automation_execution_steps SET state = 'failed', completed_at = $2, error = 'interrupted'
				WHERE state = 'running' AND execution_id IN (SELECT id FROM x) RETURNING 1)
			SELECT count(*) FROM x`, e.now().Add(-sweepAfter), e.now()).Scan(&n)
	})
	return n, err
}

// sweepAfter is longer than the total delay a graph may hold plus every
// action's time.
const sweepAfter = 3 * time.Hour

// Run fires workflows' schedules every minute and sweeps stale executions
// every hour, until ctx ends, then waits for running executions. It also
// sets the context background executions run under.
func (e *Engine) Run(ctx context.Context) {
	e.mu.Lock()
	e.base = ctx
	e.mu.Unlock()
	defer e.wg.Wait()
	if _, err := e.Sweep(ctx); err != nil {
		e.log.Warn("automation: sweeping failed", "err", err)
	}
	e.resumeDue(ctx)
	started := e.now()
	minute := time.NewTicker(time.Minute)
	hour := time.NewTicker(time.Hour)
	defer minute.Stop()
	defer hour.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case t := <-minute.C:
			e.fireSchedules(ctx, t)
			e.resumeDue(ctx)
			// Right after a start, devices look quiet because this server
			// was not listening; judge them once the agents had time to
			// check in.
			if e.now().Sub(started) >= offlineSettle {
				if _, err := e.AnnounceOffline(ctx); err != nil && ctx.Err() == nil {
					e.log.Warn("automation: announcing offline devices failed", "err", err)
				}
			}
		case <-hour.C:
			if _, err := e.Sweep(ctx); err != nil {
				e.log.Warn("automation: sweeping failed", "err", err)
			}
		}
	}
}

// fireSchedules emits a schedule event for each enabled workflow whose cron
// expression names the minute of t. Two servers firing the same minute run
// the workflow once: the execution's insert collides.
func (e *Engine) fireSchedules(ctx context.Context, t time.Time) {
	t = t.UTC().Truncate(time.Minute)
	sys := access.System("automation")
	var due []*Workflow
	err := e.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+workflowColumns+` FROM automation_workflows WHERE enabled AND graph @> '{"nodes":[{"type":"trigger","config":{"kind":"schedule"}}]}'`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			w, err := scanWorkflow(rows, sys)
			if err != nil {
				return err
			}
			if scheduleDue(w, t) {
				due = append(due, w)
			}
		}
		return rows.Err()
	})
	if err != nil {
		e.log.Warn("automation: reading schedules failed", "err", err)
		return
	}
	for _, w := range due {
		e.Emit(ScheduleEvent{Workflow: w.ID, Org: w.OrganizationID, At: t})
	}
}

func scheduleDue(w *Workflow, t time.Time) bool {
	n, ok := w.Graph.Trigger()
	if !ok {
		return false
	}
	c, err := n.config()
	if err != nil || c.Kind != EventSchedule {
		return false
	}
	spec, err := parseCron(c.Cron)
	return err == nil && spec.matches(t)
}

// ---------------------------------------------------------------------------
// Conditions
// ---------------------------------------------------------------------------

func (e *Engine) loadFacts(ctx context.Context, org, device uuid.UUID) (*DeviceFacts, error) {
	var f DeviceFacts
	err := e.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, `SELECT name, platform, device_group_id FROM devices WHERE id = $1 AND organization_id = $2`,
			device, org).Scan(&f.Name, &f.Platform, &f.GroupID); err != nil {
			return err
		}
		rows, err := tx.Query(ctx, `SELECT tag FROM device_tags WHERE device_id = $1 ORDER BY tag`, device)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var t string
			if err := rows.Scan(&t); err != nil {
				return err
			}
			f.Tags = append(f.Tags, t)
		}
		return rows.Err()
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, errors.New("the device does not exist in the workflow's organization")
	}
	return &f, err
}

// evaluate answers a condition node.
func (e *Engine) evaluate(ctx context.Context, env *Env, c nodeConfig) (bool, map[string]any, error) {
	switch c.Kind {
	case CondAlertKind:
		k, _ := env.Event.Fields()["alertKind"].(string)
		return k == c.Value, map[string]any{"alertKind": k, "wanted": c.Value}, nil
	case CondExpression:
		terms, err := parseExpression(c.Expression)
		if err != nil {
			return false, nil, err
		}
		ok := true
		for _, t := range terms {
			got, err := e.fieldHolds(ctx, env, t)
			if err != nil {
				return false, nil, err
			}
			ok = ok && got
		}
		return ok, map[string]any{"expression": c.Expression}, nil
	}
	d, err := env.Device(ctx)
	if err != nil {
		return false, nil, err
	}
	switch c.Kind {
	case CondPlatform:
		return d.Platform == c.Value, map[string]any{"platform": d.Platform, "wanted": c.Value}, nil
	case CondGroup:
		g := ""
		if d.GroupID != nil {
			g = d.GroupID.String()
		}
		return g == c.Value, map[string]any{"groupId": g, "wanted": c.Value}, nil
	case CondTag:
		return contains(d.Tags, c.Value), map[string]any{"tags": d.Tags, "wanted": c.Value}, nil
	}
	return false, nil, fmt.Errorf("unknown condition %q", c.Kind)
}

func (e *Engine) fieldHolds(ctx context.Context, env *Env, t term) (bool, error) {
	var eq bool
	switch t.field {
	case "alertKind", "severity":
		v, _ := env.Event.Fields()[t.field].(string)
		eq = v == t.value
	default:
		d, err := env.Device(ctx)
		if err != nil {
			return false, err
		}
		switch t.field {
		case "platform":
			eq = d.Platform == t.value
		case "groupId":
			eq = d.GroupID != nil && d.GroupID.String() == t.value
		case "tag":
			eq = contains(d.Tags, t.value)
		}
	}
	return eq != t.negate, nil
}

func contains(list []string, s string) bool {
	for _, x := range list {
		if x == s {
			return true
		}
	}
	return false
}

// ---------------------------------------------------------------------------
// Actions
// ---------------------------------------------------------------------------

func (e *Engine) runScript(ctx context.Context, env *Env, c nodeConfig) (map[string]any, error) {
	if e.deps.Scripts == nil {
		return nil, errors.New("running scripts is not available")
	}
	if env.Event.DeviceID() == uuid.Nil {
		return nil, errors.New("this run has no device to run the script on")
	}
	script, err := uuid.Parse(c.ScriptID)
	if err != nil {
		return nil, errors.New("the script is not valid")
	}
	if _, err := env.Device(ctx); err != nil {
		return nil, err
	}
	job, err := e.deps.Scripts.RunScript(ctx, env.Workflow.OrganizationID, env.Event.DeviceID(), script, c.Args)
	if err != nil {
		return nil, err
	}
	return map[string]any{"jobId": job.String(), "deviceId": env.Event.DeviceID().String()}, nil
}

func (e *Engine) sendEmail(ctx context.Context, env *Env, c nodeConfig) (map[string]any, error) {
	if e.deps.Mail == nil {
		return nil, errors.New("e-mail is not available")
	}
	vars := map[string]string{}
	for k, v := range env.Event.Fields() {
		if s, ok := v.(string); ok {
			vars[k] = s
		}
	}
	if env.Event.DeviceID() != uuid.Nil {
		if d, err := env.Device(ctx); err == nil {
			vars["deviceName"] = d.Name
		}
	}
	vars["workflowName"] = env.Workflow.Name
	subject := oneLine(expand(c.Subject, vars))
	body := expand(c.Body, vars)
	if err := e.deps.Mail.SendNotification(ctx, env.Workflow.OrganizationID, c.To, subject, body); err != nil {
		return nil, err
	}
	return map[string]any{"to": c.To, "subject": subject}, nil
}

// expand replaces {{name}} with the event's facts.
func expand(s string, vars map[string]string) string {
	for k, v := range vars {
		s = strings.ReplaceAll(s, "{{"+k+"}}", v)
	}
	return s
}

func oneLine(s string) string {
	return strings.Join(strings.Fields(strings.NewReplacer("\r", " ", "\n", " ").Replace(s)), " ")
}

func (e *Engine) suppressAlert(ctx context.Context, env *Env, _ nodeConfig) (map[string]any, error) {
	if e.deps.Alerts == nil {
		return nil, errors.New("suppressing alerts is not available")
	}
	ev, ok := env.Event.(AlertEvent)
	if !ok {
		return nil, errors.New("only a workflow started by an alert can suppress it")
	}
	if err := e.deps.Alerts.Suppress(ctx, ev.AlertID); err != nil {
		return nil, err
	}
	return map[string]any{"alertId": ev.AlertID.String()}, nil
}

func (e *Engine) addTag(ctx context.Context, env *Env, c nodeConfig) (map[string]any, error) {
	return e.changeTag(ctx, env, c.Tag, true)
}

func (e *Engine) removeTag(ctx context.Context, env *Env, c nodeConfig) (map[string]any, error) {
	return e.changeTag(ctx, env, c.Tag, false)
}

func (e *Engine) changeTag(ctx context.Context, env *Env, tag string, add bool) (map[string]any, error) {
	if _, err := env.Device(ctx); err != nil {
		return nil, err
	}
	dev, org := env.Event.DeviceID(), env.Workflow.OrganizationID
	action := "device.tag_add"
	if !add {
		action = "device.tag_remove"
	}
	err := e.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var err error
		if add {
			_, err = tx.Exec(ctx, `INSERT INTO device_tags (device_id, organization_id, tag) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING`, dev, org, tag)
		} else {
			_, err = tx.Exec(ctx, `DELETE FROM device_tags WHERE device_id = $1 AND tag = $2`, dev, tag)
		}
		if err != nil {
			return err
		}
		return e.audit.Write(ctx, tx, audit.Event{
			Actor: audit.SystemActor("automation"), Action: action, Outcome: audit.Success, OrganizationID: org, DeviceID: dev,
			TargetType: "device", TargetID: dev.String(), Details: map[string]any{"tag": tag, "workflow": env.Workflow.ID.String()},
		})
	})
	if err != nil {
		return nil, err
	}
	env.facts = nil
	return map[string]any{"tag": tag, "added": add}, nil
}

// moveGroup puts the device in a group of its own site.
func (e *Engine) moveGroup(ctx context.Context, env *Env, c nodeConfig) (map[string]any, error) {
	if _, err := env.Device(ctx); err != nil {
		return nil, err
	}
	group, err := uuid.Parse(c.GroupID)
	if err != nil {
		return nil, errors.New("the group is not valid")
	}
	dev, org := env.Event.DeviceID(), env.Workflow.OrganizationID
	err = e.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		tag, err := tx.Exec(ctx, `UPDATE devices d SET device_group_id = g.id
			FROM device_groups g WHERE d.id = $1 AND d.organization_id = $2 AND g.id = $3 AND g.site_id = d.site_id`, dev, org, group)
		if err != nil {
			return err
		}
		if tag.RowsAffected() == 0 {
			return errors.New("the group is not in the device's site")
		}
		return e.audit.Write(ctx, tx, audit.Event{
			Actor: audit.SystemActor("automation"), Action: "device.move_group", Outcome: audit.Success, OrganizationID: org, DeviceID: dev,
			TargetType: "device", TargetID: dev.String(), Details: map[string]any{"groupId": group.String(), "workflow": env.Workflow.ID.String()},
		})
	})
	if err != nil {
		return nil, err
	}
	env.facts = nil
	return map[string]any{"groupId": group.String()}, nil
}

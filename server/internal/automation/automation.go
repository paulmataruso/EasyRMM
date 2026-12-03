// Package automation is the visual automation engine (ADR-0093): workflows
// built in the console as graphs of triggers, conditions, actions and
// delays, and the engine that runs them when events happen.
package automation

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"time"
	"unicode"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Workflow is an automation.
type Workflow struct {
	ID             uuid.UUID     `json:"id"`
	OrganizationID uuid.UUID     `json:"organizationId"`
	Name           string        `json:"name"`
	Description    string        `json:"description"`
	Graph          WorkflowGraph `json:"graph"`
	Enabled        bool          `json:"enabled"`
	CreatedBy      *uuid.UUID    `json:"createdBy"`
	CreatedAt      time.Time     `json:"createdAt"`
	UpdatedAt      time.Time     `json:"updatedAt"`
	CanManage      bool          `json:"canManage"`
}

// Execution states.
const (
	StateRunning   = "running"
	StateWaiting   = "waiting"
	StateCompleted = "completed"
	StateFailed    = "failed"
	StatePending   = "pending"
	StateSkipped   = "skipped"
)

// Run is one execution of a workflow.
type Run struct {
	ID             uuid.UUID      `json:"id"`
	WorkflowID     uuid.UUID      `json:"workflowId"`
	WorkflowName   string         `json:"workflowName,omitempty"`
	OrganizationID uuid.UUID      `json:"organizationId"`
	TriggerEvent   map[string]any `json:"triggerEvent"`
	State          string         `json:"state"`
	StartedAt      time.Time      `json:"startedAt"`
	CompletedAt    *time.Time     `json:"completedAt"`
	Error          string         `json:"error,omitempty"`
	// Steps are set when one execution is read.
	Steps []Step `json:"steps,omitempty"`
}

// Step is one node's turn in an execution.
type Step struct {
	ID          uuid.UUID      `json:"id"`
	Seq         int            `json:"seq"`
	NodeID      string         `json:"nodeId"`
	NodeType    string         `json:"nodeType"`
	State       string         `json:"state"`
	StartedAt   *time.Time     `json:"startedAt"`
	CompletedAt *time.Time     `json:"completedAt"`
	Input       map[string]any `json:"input,omitempty"`
	Output      map[string]any `json:"output,omitempty"`
	Error       string         `json:"error,omitempty"`
}

// Input creates a workflow.
type Input struct {
	OrganizationID uuid.UUID      `json:"organizationId"`
	Name           string         `json:"name"`
	Description    string         `json:"description"`
	Graph          *WorkflowGraph `json:"graph"`
	Enabled        bool           `json:"enabled"`
}

// Patch changes a workflow; nil fields stay as they are.
type Patch struct {
	Name        *string        `json:"name"`
	Description *string        `json:"description"`
	Graph       *WorkflowGraph `json:"graph"`
	Enabled     *bool          `json:"enabled"`
}

// Service stores workflows and their executions.
type Service struct {
	db    *database.DB
	audit *audit.Logger
	now   func() time.Time
}

// New builds the service.
func New(db *database.DB, auditLog *audit.Logger) *Service {
	return &Service{db: db, audit: auditLog, now: time.Now}
}

func clean(s string, keepNewlines bool) string {
	s = strings.ToValidUTF8(s, "�")
	s = strings.Map(func(r rune) rune {
		if r == '\t' || (keepNewlines && r == '\n') {
			return r
		}
		if unicode.IsControl(r) {
			return -1
		}
		return r
	}, s)
	return strings.TrimSpace(s)
}

func checkText(f apperr.Fields, name, description string) {
	f.Check(name != "" && len([]rune(name)) <= MaxName, "name", "Enter a name of up to 200 characters.")
	f.Check(len([]rune(description)) <= MaxDescription, "description", "Use at most 2000 characters.")
}

// checkGraph validates a graph in full when the workflow is enabled; a
// disabled draft only has to be within limits, so the editor can save work
// in progress.
func checkGraph(g *WorkflowGraph, enabled bool) error {
	if enabled {
		return g.Validate()
	}
	f := apperr.Fields{}
	f.Check(len(g.Nodes) <= MaxNodes, "graph", "Use at most 100 nodes.")
	f.Check(len(g.Edges) <= MaxEdges, "graph", "Use at most 300 connections.")
	return f.Err()
}

func normalize(g *WorkflowGraph) {
	if g.Nodes == nil {
		g.Nodes = []Node{}
	}
	if g.Edges == nil {
		g.Edges = []Edge{}
	}
	for i := range g.Nodes {
		if len(g.Nodes[i].Config) == 0 {
			g.Nodes[i].Config = json.RawMessage(`{}`)
		}
	}
}

const workflowColumns = `id, organization_id, name, description, graph, enabled, created_by, created_at, updated_at`

func scanWorkflow(row pgx.Row, c access.Caller) (*Workflow, error) {
	var w Workflow
	var graph []byte
	if err := row.Scan(&w.ID, &w.OrganizationID, &w.Name, &w.Description, &graph, &w.Enabled, &w.CreatedBy, &w.CreatedAt, &w.UpdatedAt); err != nil {
		return nil, err
	}
	if err := json.Unmarshal(graph, &w.Graph); err != nil {
		return nil, err
	}
	normalize(&w.Graph)
	w.CanManage = c.Can(rbac.PermAutomationManage, rbac.Org(w.OrganizationID))
	return &w, nil
}

func writeError(err error) error {
	switch {
	case database.IsUniqueViolation(err):
		return apperr.Conflict("name_taken", "Another workflow in this organization has that name.")
	case database.IsForeignKeyViolation(err):
		return apperr.Invalid("organizationId", "That organization does not exist.")
	}
	return err
}

// Create saves a new workflow.
func (s *Service) Create(ctx context.Context, c access.Caller, in Input) (*Workflow, error) {
	if in.OrganizationID == uuid.Nil {
		return nil, apperr.Invalid("organizationId", "Choose an organization.")
	}
	if err := c.Require(rbac.PermAutomationManage, rbac.Org(in.OrganizationID)); err != nil {
		return nil, err
	}
	name, desc := clean(in.Name, false), clean(in.Description, true)
	f := apperr.Fields{}
	checkText(f, name, desc)
	if err := f.Err(); err != nil {
		return nil, err
	}
	g := WorkflowGraph{}
	if in.Graph != nil {
		g = *in.Graph
	}
	normalize(&g)
	if err := checkGraph(&g, in.Enabled); err != nil {
		return nil, err
	}
	raw, err := json.Marshal(g)
	if err != nil {
		return nil, err
	}
	var id uuid.UUID
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var by *uuid.UUID
		if c.Actor.ID != uuid.Nil {
			by = &c.Actor.ID
		}
		if err := tx.QueryRow(ctx, `INSERT INTO automation_workflows (organization_id, name, description, graph, enabled, created_by)
			VALUES ($1, $2, $3, $4, $5, $6) RETURNING id`, in.OrganizationID, name, desc, raw, in.Enabled, by).Scan(&id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: c.Actor, Action: "automation.create", Outcome: audit.Success, OrganizationID: in.OrganizationID,
			TargetType: "automation", TargetID: id.String(),
			Details: map[string]any{"name": name, "enabled": in.Enabled, "nodes": len(g.Nodes)},
		})
	})
	if err != nil {
		return nil, writeError(err)
	}
	return s.Get(ctx, c, id)
}

// Get returns a workflow with its graph.
func (s *Service) Get(ctx context.Context, c access.Caller, id uuid.UUID) (*Workflow, error) {
	var w *Workflow
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		w, err = scanWorkflow(tx.QueryRow(ctx, `SELECT `+workflowColumns+` FROM automation_workflows WHERE id = $1`, id), c)
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) || (err == nil && !c.Can(rbac.PermAutomationView, rbac.Org(w.OrganizationID))) {
		return nil, apperr.NotFound()
	}
	return w, err
}

// List returns the workflows the caller may see, newest first, optionally of
// one organization.
func (s *Service) List(ctx context.Context, c access.Caller, org uuid.UUID) ([]*Workflow, error) {
	if !c.CanAnywhere(rbac.PermAutomationView) {
		return nil, apperr.Forbidden()
	}
	out := []*Workflow{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+workflowColumns+` FROM automation_workflows
			WHERE ($1::uuid IS NULL OR organization_id = $1) ORDER BY lower(name), id`, nullID(org))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			w, err := scanWorkflow(rows, c)
			if err != nil {
				return err
			}
			if c.Can(rbac.PermAutomationView, rbac.Org(w.OrganizationID)) {
				out = append(out, w)
			}
		}
		return rows.Err()
	})
	return out, err
}

// Update changes a workflow. Turning it on needs a graph that validates.
func (s *Service) Update(ctx context.Context, c access.Caller, id uuid.UUID, p Patch) (*Workflow, error) {
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		cur, err := scanWorkflow(tx.QueryRow(ctx, `SELECT `+workflowColumns+` FROM automation_workflows WHERE id = $1 FOR UPDATE`, id), c)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		if !c.Can(rbac.PermAutomationView, rbac.Org(cur.OrganizationID)) {
			return apperr.NotFound()
		}
		if err := c.Require(rbac.PermAutomationManage, rbac.Org(cur.OrganizationID)); err != nil {
			return err
		}
		name, desc, enabled, g := cur.Name, cur.Description, cur.Enabled, cur.Graph
		if p.Name != nil {
			name = clean(*p.Name, false)
		}
		if p.Description != nil {
			desc = clean(*p.Description, true)
		}
		if p.Enabled != nil {
			enabled = *p.Enabled
		}
		if p.Graph != nil {
			g = *p.Graph
			normalize(&g)
		}
		f := apperr.Fields{}
		checkText(f, name, desc)
		if err := f.Err(); err != nil {
			return err
		}
		if err := checkGraph(&g, enabled); err != nil {
			return err
		}
		raw, err := json.Marshal(g)
		if err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `UPDATE automation_workflows SET name = $2, description = $3, graph = $4, enabled = $5 WHERE id = $1`,
			id, name, desc, raw, enabled); err != nil {
			return err
		}
		action := "automation.update"
		switch {
		case p.Enabled != nil && enabled != cur.Enabled && enabled:
			action = "automation.enable"
		case p.Enabled != nil && enabled != cur.Enabled:
			action = "automation.disable"
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: c.Actor, Action: action, Outcome: audit.Success, OrganizationID: cur.OrganizationID,
			TargetType: "automation", TargetID: id.String(),
			Details: map[string]any{"name": name, "enabled": enabled, "nodes": len(g.Nodes), "graphChanged": p.Graph != nil},
		})
	})
	if err != nil {
		return nil, writeError(err)
	}
	return s.Get(ctx, c, id)
}

// SetEnabled turns a workflow on or off.
func (s *Service) SetEnabled(ctx context.Context, c access.Caller, id uuid.UUID, on bool) (*Workflow, error) {
	return s.Update(ctx, c, id, Patch{Enabled: &on})
}

// Delete removes a workflow and, with it, its executions.
func (s *Service) Delete(ctx context.Context, c access.Caller, id uuid.UUID) error {
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var org uuid.UUID
		var name string
		err := tx.QueryRow(ctx, `SELECT organization_id, name FROM automation_workflows WHERE id = $1 FOR UPDATE`, id).Scan(&org, &name)
		if errors.Is(err, pgx.ErrNoRows) || (err == nil && !c.Can(rbac.PermAutomationView, rbac.Org(org))) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		if err := c.Require(rbac.PermAutomationManage, rbac.Org(org)); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM automation_workflows WHERE id = $1`, id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: c.Actor, Action: "automation.delete", Outcome: audit.Success, OrganizationID: org,
			TargetType: "automation", TargetID: id.String(), Details: map[string]any{"name": name},
		})
	})
}

// ListRuns returns a workflow's executions, newest first.
func (s *Service) ListRuns(ctx context.Context, c access.Caller, workflow uuid.UUID, limit int) ([]*Run, error) {
	if _, err := s.Get(ctx, c, workflow); err != nil {
		return nil, err
	}
	if limit < 1 || limit > 200 {
		limit = 50
	}
	out := []*Run{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+runColumns+` FROM automation_executions e JOIN automation_workflows w ON w.id = e.workflow_id
			WHERE e.workflow_id = $1 ORDER BY e.started_at DESC, e.id LIMIT $2`, workflow, limit)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			r, err := scanRun(rows)
			if err != nil {
				return err
			}
			out = append(out, r)
		}
		return rows.Err()
	})
	return out, err
}

// GetRun returns one execution with its steps.
func (s *Service) GetRun(ctx context.Context, c access.Caller, id uuid.UUID) (*Run, error) {
	var r *Run
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		r, err = scanRun(tx.QueryRow(ctx, `SELECT `+runColumns+` FROM automation_executions e JOIN automation_workflows w ON w.id = e.workflow_id
			WHERE e.id = $1`, id))
		if err != nil {
			return err
		}
		if !c.Can(rbac.PermAutomationView, rbac.Org(r.OrganizationID)) {
			return pgx.ErrNoRows
		}
		rows, err := tx.Query(ctx, `SELECT id, seq, node_id, node_type, state, started_at, completed_at, input, output, coalesce(error, '')
			FROM automation_execution_steps WHERE execution_id = $1 ORDER BY seq`, id)
		if err != nil {
			return err
		}
		defer rows.Close()
		r.Steps = []Step{}
		for rows.Next() {
			var st Step
			var in, out []byte
			if err := rows.Scan(&st.ID, &st.Seq, &st.NodeID, &st.NodeType, &st.State, &st.StartedAt, &st.CompletedAt, &in, &out, &st.Error); err != nil {
				return err
			}
			_ = json.Unmarshal(in, &st.Input)
			_ = json.Unmarshal(out, &st.Output)
			r.Steps = append(r.Steps, st)
		}
		return rows.Err()
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return r, err
}

const runColumns = `e.id, e.workflow_id, w.name, e.organization_id, e.trigger_event, e.state, e.started_at, e.completed_at, coalesce(e.error, '')`

func scanRun(row pgx.Row) (*Run, error) {
	var r Run
	var ev []byte
	if err := row.Scan(&r.ID, &r.WorkflowID, &r.WorkflowName, &r.OrganizationID, &ev, &r.State, &r.StartedAt, &r.CompletedAt, &r.Error); err != nil {
		return nil, err
	}
	_ = json.Unmarshal(ev, &r.TriggerEvent)
	return &r, nil
}

func nullID(id uuid.UUID) *uuid.UUID {
	if id == uuid.Nil {
		return nil
	}
	return &id
}

-- Visual automation engine (ADR-0093): workflows stored as JSON graphs, the
-- executions that ran them, each execution's steps, and the device tags the
-- engine's conditions and actions work with.

-- +goose Up

CREATE TABLE automation_workflows (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    name            text NOT NULL CHECK (length(name) BETWEEN 1 AND 200),
    description     text NOT NULL DEFAULT '' CHECK (length(description) <= 2000),
    graph           jsonb NOT NULL DEFAULT '{"nodes":[],"edges":[]}',
    enabled         boolean NOT NULL DEFAULT false,
    created_by      uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX automation_workflows_name_key ON automation_workflows (organization_id, lower(name));
CREATE INDEX automation_workflows_enabled_idx ON automation_workflows (organization_id) WHERE enabled;
CREATE TRIGGER automation_workflows_touch BEFORE UPDATE ON automation_workflows
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

CREATE TABLE automation_executions (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    workflow_id     uuid NOT NULL REFERENCES automation_workflows (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL,
    trigger_event   jsonb NOT NULL,
    state           text NOT NULL DEFAULT 'running' CHECK (state IN ('running', 'completed', 'failed')),
    started_at      timestamptz NOT NULL DEFAULT now(),
    completed_at    timestamptz,
    error           text
);
CREATE INDEX automation_executions_workflow_idx ON automation_executions (workflow_id, started_at DESC);
CREATE INDEX automation_executions_org_idx ON automation_executions (organization_id, started_at DESC);
-- A schedule fires a workflow once per minute even when several servers try.
CREATE UNIQUE INDEX automation_executions_schedule_key ON automation_executions (workflow_id, (trigger_event ->> 'scheduledFor'))
    WHERE trigger_event ->> 'kind' = 'schedule';
CREATE INDEX automation_executions_running_idx ON automation_executions (started_at) WHERE state = 'running';

CREATE TABLE automation_execution_steps (
    id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    execution_id uuid NOT NULL REFERENCES automation_executions (id) ON DELETE CASCADE,
    seq          integer NOT NULL,
    node_id      text NOT NULL,
    node_type    text NOT NULL,
    state        text NOT NULL CHECK (state IN ('pending', 'running', 'completed', 'failed', 'skipped')),
    started_at   timestamptz,
    completed_at timestamptz,
    input        jsonb,
    output       jsonb,
    error        text,
    UNIQUE (execution_id, node_id)
);

-- Free-form labels on a device. Conditions read them and the add and remove
-- tag actions change them.
CREATE TABLE device_tags (
    device_id       uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL,
    tag             text NOT NULL CHECK (length(tag) BETWEEN 1 AND 64),
    created_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (device_id, tag)
);
CREATE INDEX device_tags_org_idx ON device_tags (organization_id, tag);

-- Row-level security: everything belongs to an organization.
ALTER TABLE automation_workflows ENABLE ROW LEVEL SECURITY;
ALTER TABLE automation_workflows FORCE ROW LEVEL SECURITY;
CREATE POLICY automation_workflows_tenant ON automation_workflows
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')));

ALTER TABLE automation_executions ENABLE ROW LEVEL SECURITY;
ALTER TABLE automation_executions FORCE ROW LEVEL SECURITY;
CREATE POLICY automation_executions_tenant ON automation_executions
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')));

-- A step is visible when its execution is: the subquery runs under the
-- execution table's own policy.
ALTER TABLE automation_execution_steps ENABLE ROW LEVEL SECURITY;
ALTER TABLE automation_execution_steps FORCE ROW LEVEL SECURITY;
CREATE POLICY automation_execution_steps_tenant ON automation_execution_steps
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM automation_executions e WHERE e.id = execution_id))
    WITH CHECK (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM automation_executions e WHERE e.id = execution_id));

ALTER TABLE device_tags ENABLE ROW LEVEL SECURITY;
ALTER TABLE device_tags FORCE ROW LEVEL SECURITY;
CREATE POLICY device_tags_tenant ON device_tags
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')));

GRANT SELECT, INSERT, UPDATE, DELETE ON automation_workflows, automation_executions,
    automation_execution_steps, device_tags TO easyrmm_app;

-- +goose Down
DROP TABLE device_tags;
DROP TABLE automation_execution_steps;
DROP TABLE automation_executions;
DROP TABLE automation_workflows;

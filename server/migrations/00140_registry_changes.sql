-- The registry editor's changes (ADR-0067, slice 2): one row per item of a
-- registry change, written when the agent's result arrives and never
-- changed. It holds what changed, where, by whom and with what outcome, and
-- the sizes and types before and after; no data. The data of a change (its
-- backup and its new values) lives in the run's result and the job's input,
-- which retention removes; undo is offered only while it is kept.

-- +goose Up
CREATE TABLE registry_changes (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    device_id       uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    job_id          uuid NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
    run_id          uuid NOT NULL REFERENCES job_runs (id) ON DELETE CASCADE,
    item_index      integer NOT NULL CHECK (item_index >= 0),
    hive            text NOT NULL CHECK (hive IN ('HKLM', 'HKU', 'HKCR', 'HKCC')),
    view            text NOT NULL CHECK (view IN ('64', '32')),
    path            text[] NOT NULL,
    value_name      text,
    action          text NOT NULL CHECK (action IN ('create_key', 'set_value', 'delete_value', 'delete_key', 'restore_key', 'remove_created_key')),
    ok              boolean NOT NULL,
    code            text NOT NULL CHECK (length(code) <= 32),
    message         text NOT NULL DEFAULT '' CHECK (length(message) <= 1000),
    existed_before  boolean,
    before_type     integer,
    before_size     integer,
    after_type      integer,
    after_size      integer,
    protected       boolean NOT NULL DEFAULT false,
    undoes_run_id   uuid,
    created_by      uuid REFERENCES users (id) ON DELETE SET NULL,
    created_by_label text NOT NULL DEFAULT '' CHECK (length(created_by_label) <= 320),
    created_at      timestamptz NOT NULL DEFAULT now(),
    UNIQUE (run_id, item_index),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE
);
CREATE INDEX registry_changes_device_idx ON registry_changes (device_id, created_at DESC);
CREATE INDEX registry_changes_undoes_idx ON registry_changes (undoes_run_id) WHERE undoes_run_id IS NOT NULL;
ALTER TABLE registry_changes ENABLE ROW LEVEL SECURITY;
ALTER TABLE registry_changes FORCE ROW LEVEL SECURITY;
-- Seen by the callers who see the device's site; written by the result path,
-- as the system.
CREATE POLICY registry_changes_read ON registry_changes FOR SELECT USING (
    easyrmm_scope_all()
    OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
    OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
);
CREATE POLICY registry_changes_insert ON registry_changes FOR INSERT WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT ON registry_changes TO easyrmm_app;

-- +goose Down
DROP TABLE registry_changes;

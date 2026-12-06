-- Hyper-V failure safety, the server's half (ADR-0099 section 14, docs/notes/hyperv-safety-contract.md): the record of
-- every operation, the server's reboot hold, the time of the last host read, and the marks a held run carries.
-- The integrator renumbers this file.

-- +goose Up

-- The organization's limit: no progress for this many hours and a held restart goes ahead (the contract's _hold).
ALTER TABLE organizations ADD COLUMN hyperv_reboot_hold_hours smallint NOT NULL DEFAULT 8
    CHECK (hyperv_reboot_hold_hours BETWEEN 1 AND 48);

-- One row per operation. id is the opId the console made; it is the idempotency key. The server settles a record only
-- from the host's journal (op_status) and the job read by ID, never from a timer that cancels anything.
CREATE TABLE hyperv_operations (
    id                    uuid PRIMARY KEY,
    organization_id       uuid NOT NULL,
    site_id               uuid NOT NULL,
    device_id             uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    -- Other hosts the operation touches (wave 3); the hold and the lock apply to them too.
    peer_device_ids       uuid[] NOT NULL DEFAULT '{}',
    kind                  text NOT NULL CHECK (kind ~ '^[a-z][a-z_]{0,29}$'),
    action                text NOT NULL,
    vm_id                 text,
    vm_name               text,
    host_name             text NOT NULL DEFAULT '',
    parts                 text[] NOT NULL DEFAULT '{}',
    steps                 jsonb NOT NULL DEFAULT '[]',
    outputs               jsonb NOT NULL DEFAULT '[]',
    safe_state            jsonb,
    percent               integer NOT NULL DEFAULT 0 CHECK (percent BETWEEN 0 AND 100),
    state                 text NOT NULL CHECK (state IN ('recorded', 'sent', 'running', 'succeeded', 'failed', 'canceled',
                          'interrupted', 'rolled_back', 'adopted', 'not_started', 'unknown', 'abandoned')),
    epoch                 integer NOT NULL DEFAULT 1 CHECK (epoch >= 1),
    -- The server's hold: true while the record is open and the hold has not lapsed or been released.
    hold                  boolean NOT NULL DEFAULT true,
    hold_started_at       timestamptz NOT NULL DEFAULT now(),
    last_progress_at      timestamptz NOT NULL DEFAULT now(),
    hold_stalled_seconds  integer NOT NULL DEFAULT 28800 CHECK (hold_stalled_seconds > 0),
    hold_ceiling_seconds  integer NOT NULL DEFAULT 604800 CHECK (hold_ceiling_seconds > 0),
    hold_released_by      text,
    hold_expiring_at      timestamptz,
    hold_long_at          timestamptz,
    -- Bytes this operation reserves: {"<deviceId>": {"<volumeId>": bytes}}. The server sums these over the open records of a host.
    reserved              jsonb NOT NULL DEFAULT '{}',
    created_by            uuid,
    created_by_label      text NOT NULL DEFAULT '',
    created_at            timestamptz NOT NULL DEFAULT now(),
    job_id                uuid,
    run_id                uuid,
    winmod_job_ids        text[] NOT NULL DEFAULT '{}',
    -- A hash of what moves in the journal entry, to see progress on the server's clock.
    progress_hash         text NOT NULL DEFAULT '',
    last_observed_at      timestamptz,
    settled_at            timestamptz,
    adopted               boolean NOT NULL DEFAULT false,
    -- Set when the record was closed while its host could not be reached: op_close is sent at the host's next contact.
    close_pending         boolean NOT NULL DEFAULT false,
    -- Set when the last read was cut and did not show this record: the next read asks for it by ID.
    reread                boolean NOT NULL DEFAULT false,
    detail                jsonb NOT NULL DEFAULT '{}',
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE,
    CHECK ((state IN ('recorded', 'sent', 'running', 'interrupted', 'adopted', 'unknown')) = (settled_at IS NULL))
);
CREATE INDEX hyperv_operations_open_idx ON hyperv_operations (device_id) WHERE settled_at IS NULL;
CREATE INDEX hyperv_operations_held_idx ON hyperv_operations (device_id) WHERE hold;
CREATE INDEX hyperv_operations_peers_idx ON hyperv_operations USING gin (peer_device_ids) WHERE settled_at IS NULL;
CREATE INDEX hyperv_operations_device_idx ON hyperv_operations (device_id, created_at DESC);
CREATE INDEX hyperv_operations_vm_idx ON hyperv_operations (device_id, vm_id) WHERE settled_at IS NULL;
CREATE INDEX hyperv_operations_job_idx ON hyperv_operations (job_id) WHERE job_id IS NOT NULL;

ALTER TABLE hyperv_operations ENABLE ROW LEVEL SECURITY;
ALTER TABLE hyperv_operations FORCE ROW LEVEL SECURITY;
CREATE POLICY hyperv_operations_tenant ON hyperv_operations
    USING (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    );
GRANT SELECT, INSERT, UPDATE, DELETE ON hyperv_operations TO easyrmm_app;

-- The last time a host's journal was read successfully, on the server's clock (the contract's six-hour rule).
CREATE TABLE hyperv_host_reads (
    device_id uuid PRIMARY KEY REFERENCES devices (id) ON DELETE CASCADE,
    read_at   timestamptz NOT NULL,
    boot_time text NOT NULL DEFAULT '',
    runner    jsonb
);
ALTER TABLE hyperv_host_reads ENABLE ROW LEVEL SECURITY;
ALTER TABLE hyperv_host_reads FORCE ROW LEVEL SECURITY;
CREATE POLICY hyperv_host_reads_system ON hyperv_host_reads FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON hyperv_host_reads TO easyrmm_app;

-- The last time the server settled with every host after an updater rollback (one row). A rollback restores this row
-- too, so it is always older than the rollback's own audit row.
CREATE TABLE hyperv_reconcile (
    id            boolean PRIMARY KEY DEFAULT true CHECK (id),
    reconciled_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO hyperv_reconcile (id, reconciled_at) VALUES (true, now());
ALTER TABLE hyperv_reconcile ENABLE ROW LEVEL SECURITY;
ALTER TABLE hyperv_reconcile FORCE ROW LEVEL SECURITY;
CREATE POLICY hyperv_reconcile_system ON hyperv_reconcile FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE ON hyperv_reconcile TO easyrmm_app;

-- A run of a kind that restarts the computer or stops a Hyper-V service is held while a hold is live. The mark is made
-- when the job is created, from what the job is (the server cannot read a script's text in a query).
ALTER TABLE jobs ADD COLUMN hv_held boolean NOT NULL DEFAULT false;
GRANT SELECT (hv_held) ON jobs TO easyrmm_app;
-- A held run: held_at is the first time claim kept it back; a one-off run that was held waits for Run now
-- (held_confirmed_at) and never goes by itself; held_window says it belongs to a scheduled task's window.
ALTER TABLE job_runs
    ADD COLUMN held_at timestamptz,
    ADD COLUMN held_confirmed_at timestamptz,
    ADD COLUMN held_window boolean NOT NULL DEFAULT false;
GRANT SELECT (held_at, held_confirmed_at, held_window) ON job_runs TO easyrmm_app;

-- Why a queued run of a held kind waits: "hyperv_confirm" once claim kept it back and nobody confirmed it, "hyperv" while a
-- hold is live, otherwise empty. A function, so that the SQL of every run list stays short.
-- +goose StatementBegin
CREATE FUNCTION hvhold(p_run uuid) RETURNS text LANGUAGE sql STABLE AS $$
    SELECT coalesce((SELECT CASE
        WHEN r.status <> 'queued' THEN ''
        WHEN r.held_at IS NOT NULL AND r.held_confirmed_at IS NULL AND NOT r.held_window THEN 'hyperv_confirm'
        WHEN EXISTS (SELECT 1 FROM hyperv_operations o WHERE o.hold AND o.settled_at IS NULL
                     AND (o.device_id = r.device_id OR r.device_id = ANY (o.peer_device_ids))) THEN 'hyperv'
        ELSE '' END
        FROM job_runs r JOIN jobs j ON j.id = r.job_id WHERE r.id = p_run AND j.hv_held), '')
$$;
-- +goose StatementEnd

-- The alerts of the module's operations: one open alert per device, kind and operation.
CREATE UNIQUE INDEX alerts_hyperv_operation_key ON alerts (device_id, kind, subject)
    WHERE kind IN ('hyperv_operation_interrupted', 'hyperv_hold_expiring', 'hyperv_hold_long', 'hyperv_held_run') AND status <> 'resolved';

-- +goose Down

SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM alerts WHERE kind IN ('hyperv_operation_interrupted', 'hyperv_hold_expiring', 'hyperv_hold_long', 'hyperv_held_run');
DROP INDEX alerts_hyperv_operation_key;
DROP FUNCTION hvhold(uuid);
ALTER TABLE job_runs DROP COLUMN held_window, DROP COLUMN held_confirmed_at, DROP COLUMN held_at;
ALTER TABLE jobs DROP COLUMN hv_held;
DROP TABLE hyperv_reconcile;
DROP TABLE hyperv_host_reads;
DROP TABLE hyperv_operations;
ALTER TABLE organizations DROP COLUMN hyperv_reboot_hold_hours;

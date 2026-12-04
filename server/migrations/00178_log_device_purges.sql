-- A device moved to another organization leaves its earlier collected logs with
-- the organization that held it (ADR-0060). The move dialog offers to delete
-- them: the request waits seven days, can be canceled, and is carried out by a
-- worker (logsettings.PurgeDue). One row is one device's logs of one
-- organization.

-- +goose Up
CREATE TABLE log_device_purges (
    id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    -- No foreign keys: the row outlives a device or an organization that is removed.
    device_id         uuid NOT NULL,
    organization_id   uuid NOT NULL,
    device_name       text NOT NULL DEFAULT '',
    organization_name text NOT NULL DEFAULT '',
    requested_by      text NOT NULL DEFAULT '',
    requested_at      timestamptz NOT NULL DEFAULT now(),
    due_at            timestamptz NOT NULL
);
CREATE UNIQUE INDEX log_device_purges_scope ON log_device_purges (device_id, organization_id);
CREATE INDEX log_device_purges_due ON log_device_purges (due_at);
ALTER TABLE log_device_purges ENABLE ROW LEVEL SECURITY;
ALTER TABLE log_device_purges FORCE ROW LEVEL SECURITY;
CREATE POLICY log_device_purges_system ON log_device_purges TO easyrmm_app USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
CREATE POLICY log_device_purges_owner ON log_device_purges TO easyrmm_owner USING (true) WITH CHECK (true);
GRANT SELECT, INSERT, UPDATE, DELETE ON log_device_purges TO easyrmm_app;

-- +goose Down
DROP TABLE log_device_purges;

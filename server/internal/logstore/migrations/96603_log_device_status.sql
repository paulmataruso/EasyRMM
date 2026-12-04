-- How logging stands on a device (ADR-0060, Status): the last run of Configure
-- logging, item by item, and on Linux the state of the authentication log's file
-- source. The agent sends it when it changes and at least hourly; the device's
-- tab shows the last one. One row for a device.

-- +goose Up
CREATE TABLE log_device_status (
    device_id       uuid PRIMARY KEY,
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    status          jsonb NOT NULL,
    reported_at     timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE log_device_status ENABLE ROW LEVEL SECURITY;
ALTER TABLE log_device_status FORCE ROW LEVEL SECURITY;
CREATE POLICY log_device_status_tenant ON log_device_status TO easyrmm_logs_app
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')) OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))
    WITH CHECK (easyrmm_scope_all());
CREATE POLICY log_device_status_owner ON log_device_status TO easyrmm_logs_owner USING (true) WITH CHECK (true);
GRANT SELECT, INSERT, UPDATE ON log_device_status TO easyrmm_logs_app;

-- +goose Down
-- The log store is never migrated down: dropping it is deleting the logs.
SELECT 1;

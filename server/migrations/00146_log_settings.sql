-- Log settings (ADR-0060, "Settings and who"): retention, mode and quotas, at
-- the platform and per organization. They are server settings: they are not
-- sent to agents. A null column inherits (an organization's from the
-- platform's, the platform's from the built-in default: 30 days, store, the
-- device limit, no organization limit).

-- +goose Up

CREATE TABLE log_settings (
    id                       uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    -- Null is the platform's row.
    organization_id          uuid REFERENCES organizations (id) ON DELETE CASCADE,
    -- How long an organization's logs are kept (from receipt).
    retention_days           integer CHECK (retention_days IN (7, 14, 30, 60, 90, 180, 365)),
    -- store: kept and searchable; forward: sent to destinations only.
    mode                     text CHECK (mode IN ('store', 'forward')),
    -- The most compressed bytes one device stores in 24 hours, and all of an
    -- organization's devices together.
    device_daily_bytes       bigint CHECK (device_daily_bytes BETWEEN 1048576 AND 1099511627776),
    organization_daily_bytes bigint CHECK (organization_daily_bytes BETWEEN 1048576 AND 1099511627776),
    updated_at               timestamptz NOT NULL DEFAULT now(),
    updated_by               uuid REFERENCES users (id) ON DELETE SET NULL
);
CREATE UNIQUE INDEX log_settings_scope ON log_settings (organization_id) NULLS NOT DISTINCT;

-- Reading is for the server's own work (ingest asks for an organization's
-- policy with every batch) and for super administrators and organization
-- administrators in the console: the service decides who sees which.
ALTER TABLE log_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE log_settings FORCE ROW LEVEL SECURITY;
CREATE POLICY log_settings_system ON log_settings TO easyrmm_app
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
CREATE POLICY log_settings_owner ON log_settings TO easyrmm_owner USING (true) WITH CHECK (true);
GRANT SELECT, INSERT, UPDATE, DELETE ON log_settings TO easyrmm_app;

-- +goose Down
DROP TABLE log_settings;

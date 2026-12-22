-- Warranty and lifecycle (ADR-0118). Two new sources of an asset's values,
-- the maker's warranty service and the operating system lifecycle table; the
-- state of each asset's warranty lookup; the maker's API credentials, which
-- are sealed and platform-wide; and the two alert kinds' default policies.

-- +goose Up
ALTER TABLE asset_field_values DROP CONSTRAINT asset_field_values_source_check;
ALTER TABLE asset_field_values ADD CONSTRAINT asset_field_values_source_check
    CHECK (source IN ('agent', 'manual', 'vendor', 'catalog'));
ALTER TABLE asset_field_values DROP CONSTRAINT asset_field_values_check;
ALTER TABLE asset_field_values ADD CONSTRAINT asset_field_values_check
    CHECK (source <> 'manual' OR state = 'reported');

-- One row per asset a lookup was made for. next_at is when it is due again.
CREATE TABLE warranty_lookups (
    asset_id        uuid PRIMARY KEY REFERENCES assets (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL,
    vendor          text NOT NULL CHECK (vendor IN ('dell', 'lenovo', 'hp')),
    serial_key      text NOT NULL CHECK (length(serial_key) <= 200),
    state           text NOT NULL CHECK (state IN ('reported', 'unknown', 'unsupported', 'unavailable')),
    reason          text NOT NULL DEFAULT '' CHECK (length(reason) <= 500),
    start_date      date,
    end_date        date,
    ship_date       date,
    service_level   text NOT NULL DEFAULT '' CHECK (length(service_level) <= 200),
    looked_up_at    timestamptz NOT NULL,
    next_at         timestamptz NOT NULL
);
CREATE INDEX warranty_lookups_due_idx ON warranty_lookups (next_at);

ALTER TABLE warranty_lookups ENABLE ROW LEVEL SECURITY;
ALTER TABLE warranty_lookups FORCE ROW LEVEL SECURITY;
CREATE POLICY warranty_lookups_read ON warranty_lookups FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM assets a WHERE a.id = asset_id));
CREATE POLICY warranty_lookups_write ON warranty_lookups FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());

CREATE TABLE warranty_vendor_settings (
    vendor        text PRIMARY KEY CHECK (vendor IN ('dell', 'lenovo')),
    client_id     text NOT NULL DEFAULT '' CHECK (length(client_id) <= 200),
    sealed_secret text NOT NULL,
    last_at       timestamptz,
    last_error    text NOT NULL DEFAULT '' CHECK (length(last_error) <= 500),
    updated_at    timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE warranty_vendor_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE warranty_vendor_settings FORCE ROW LEVEL SECURITY;
CREATE POLICY warranty_vendor_settings_system ON warranty_vendor_settings
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());

GRANT SELECT, INSERT, UPDATE, DELETE ON warranty_lookups, warranty_vendor_settings TO easyrmm_app;

SELECT set_config('easyrmm.scope_all', 'on', true);
INSERT INTO alert_policies (name, description, kind, threshold, minutes, severity, enabled) VALUES
    ('Warranty ending', 'A device''s warranty ends within this many days, or has ended.', 'warranty', 30, 5, 'warning', true),
    ('Operating system support ending', 'A device''s operating system stops getting security updates within this many days, or has stopped.', 'os_support', 60, 5, 'warning', true)
ON CONFLICT DO NOTHING;

-- +goose Down
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM alerts WHERE kind IN ('warranty', 'os_support');
DELETE FROM alert_policies WHERE kind IN ('warranty', 'os_support');
DROP TABLE warranty_vendor_settings;
DROP TABLE warranty_lookups;
DELETE FROM asset_field_values WHERE source IN ('vendor', 'catalog');
ALTER TABLE asset_field_values DROP CONSTRAINT asset_field_values_check;
ALTER TABLE asset_field_values ADD CONSTRAINT asset_field_values_check CHECK (source = 'agent' OR state = 'reported');
ALTER TABLE asset_field_values DROP CONSTRAINT asset_field_values_source_check;
ALTER TABLE asset_field_values ADD CONSTRAINT asset_field_values_source_check CHECK (source IN ('agent', 'manual'));

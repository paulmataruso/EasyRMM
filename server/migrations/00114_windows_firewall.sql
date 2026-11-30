-- Windows Firewall management module (ADR-0089): per-organization policy
-- templates and the last drift check of each device against one.

-- +goose Up

-- The module names the toggle, snapshot and alert tables accept: windows_firewall
-- (this module) and winrm (ADR-0087, whose snapshots the old list refused).
ALTER TABLE windows_module_settings DROP CONSTRAINT windows_module_settings_module_check;
ALTER TABLE windows_module_settings ADD CONSTRAINT windows_module_settings_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall'));
ALTER TABLE windows_module_snapshots DROP CONSTRAINT windows_module_snapshots_module_check;
ALTER TABLE windows_module_snapshots ADD CONSTRAINT windows_module_snapshots_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall'));
ALTER TABLE alert_policies DROP CONSTRAINT alert_policies_module_check;
ALTER TABLE alert_policies ADD CONSTRAINT alert_policies_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall'));

-- What an organization expects of a device's firewall. profiles is
-- {"Public": {"enabled": true, "defaultInboundAction": "Block"}, ...}; rules is
-- [{"ensure": "present"|"absent", "displayName": "...", "direction": "...", ...}].
CREATE TABLE firewall_templates (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    name            text NOT NULL CHECK (length(name) BETWEEN 1 AND 100),
    description     text NOT NULL DEFAULT '' CHECK (length(description) <= 1000),
    -- The shipped preset this template was copied from, if any.
    preset          text NOT NULL DEFAULT '' CHECK (length(preset) <= 64),
    profiles        jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(profiles) = 'object'),
    rules           jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(rules) = 'array' AND jsonb_array_length(rules) <= 200),
    created_by      uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    UNIQUE (organization_id, name),
    UNIQUE (organization_id, id)
);
CREATE TRIGGER firewall_templates_touch BEFORE UPDATE ON firewall_templates
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

ALTER TABLE firewall_templates ENABLE ROW LEVEL SECURITY;
ALTER TABLE firewall_templates FORCE ROW LEVEL SECURITY;
-- A template belongs to an organization; a caller who holds a site of the
-- organization sees it too (the permission is checked by the service).
CREATE POLICY firewall_templates_tenant ON firewall_templates
    USING (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR EXISTS (SELECT 1 FROM sites s WHERE s.organization_id = firewall_templates.organization_id
                   AND s.id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
    );
GRANT SELECT, INSERT, UPDATE, DELETE ON firewall_templates TO easyrmm_app;

-- The last drift check of each device: one row, replaced by the next check.
CREATE TABLE firewall_drift (
    device_id       uuid PRIMARY KEY REFERENCES devices (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    template_id     uuid NOT NULL,
    status          text NOT NULL CHECK (status IN ('compliant', 'drifted')),
    -- The rules read was cut off, so a rule it does not show may still exist.
    incomplete      boolean NOT NULL DEFAULT false,
    findings        jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(findings) = 'array'),
    checked_at      timestamptz NOT NULL DEFAULT now(),
    checked_by      uuid REFERENCES users (id) ON DELETE SET NULL,
    FOREIGN KEY (organization_id, template_id) REFERENCES firewall_templates (organization_id, id) ON DELETE CASCADE,
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE
);
CREATE INDEX firewall_drift_template_idx ON firewall_drift (template_id);

ALTER TABLE firewall_drift ENABLE ROW LEVEL SECURITY;
ALTER TABLE firewall_drift FORCE ROW LEVEL SECURITY;
CREATE POLICY firewall_drift_tenant ON firewall_drift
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
GRANT SELECT, INSERT, UPDATE, DELETE ON firewall_drift TO easyrmm_app;

-- +goose Down

DROP TABLE firewall_drift;
DROP TABLE firewall_templates;
DELETE FROM alert_policies WHERE module IN ('winrm', 'windows_firewall');
DELETE FROM windows_module_snapshots WHERE module IN ('winrm', 'windows_firewall');
DELETE FROM windows_module_settings WHERE module IN ('winrm', 'windows_firewall');
ALTER TABLE alert_policies DROP CONSTRAINT alert_policies_module_check;
ALTER TABLE alert_policies ADD CONSTRAINT alert_policies_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps'));
ALTER TABLE windows_module_snapshots DROP CONSTRAINT windows_module_snapshots_module_check;
ALTER TABLE windows_module_snapshots ADD CONSTRAINT windows_module_snapshots_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps'));
ALTER TABLE windows_module_settings DROP CONSTRAINT windows_module_settings_module_check;
ALTER TABLE windows_module_settings ADD CONSTRAINT windows_module_settings_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps'));

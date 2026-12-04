-- The shared level of saved RDP credentials (ADR-0079 slice 4): a credential
-- saved at device level that every person with device.rdp_credentials.use can
-- start a session with. It is off until an organization administrator turns it
-- on, so a row here is the only way the shared level is on for an organization.

-- +goose Up
CREATE TABLE rdp_org_settings (
    organization_id uuid PRIMARY KEY REFERENCES organizations (id) ON DELETE CASCADE,
    shared_enabled  boolean NOT NULL DEFAULT false,
    updated_by      uuid REFERENCES users (id) ON DELETE SET NULL,
    updated_at      timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE rdp_org_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE rdp_org_settings FORCE ROW LEVEL SECURITY;
CREATE POLICY rdp_org_settings_tenant ON rdp_org_settings
    USING (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
    );

GRANT SELECT, INSERT, UPDATE, DELETE ON rdp_org_settings TO easyrmm_app;

-- +goose Down
DROP TABLE IF EXISTS rdp_org_settings;

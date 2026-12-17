-- Windows agent tamper protection (ADR-0116): one switch and one uninstall
-- password for each organization. The password is kept sealed (for the
-- console to show and rotate); uninstall_hash is the argon2id verifier the
-- heartbeat hands to the agent, which checks a typed code against it offline.
-- Like the compliance settings the table forces row-level security and the
-- server writes with the system scope.

-- +goose Up
CREATE TABLE agent_protection_settings (
    organization_id      uuid PRIMARY KEY REFERENCES organizations (id) ON DELETE CASCADE,
    enabled              boolean NOT NULL DEFAULT false,
    uninstall_password_ct bytea,
    uninstall_hash       bytea,
    pw_salt              bytea,
    pw_updated_at        timestamptz,
    updated_at           timestamptz NOT NULL DEFAULT now(),
    updated_by           uuid REFERENCES users (id) ON DELETE SET NULL,
    CHECK (NOT enabled OR (uninstall_hash IS NOT NULL AND pw_salt IS NOT NULL))
);

ALTER TABLE agent_protection_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE agent_protection_settings FORCE ROW LEVEL SECURITY;
CREATE POLICY agent_protection_settings_read ON agent_protection_settings FOR SELECT USING (easyrmm_scope_all()
    OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')));
CREATE POLICY agent_protection_settings_write ON agent_protection_settings FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON agent_protection_settings TO easyrmm_app;

-- At most one unresolved tamper alert for a device (the policy-less alert of
-- the agents service, like repair_failed).
CREATE UNIQUE INDEX alerts_agent_tamper_key ON alerts (device_id, subject)
    WHERE kind = 'agent_tamper' AND status <> 'resolved';

-- +goose Down
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM alerts WHERE kind = 'agent_tamper';
DROP INDEX alerts_agent_tamper_key;
DROP TABLE agent_protection_settings;

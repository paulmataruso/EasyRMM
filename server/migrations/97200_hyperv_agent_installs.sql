-- Hyper-V access, the one-click agent install (ADR-0104, WP-A6): one row per install of the EasyRMM agent in a virtual
-- machine. The row holds no password, key or token: only the token's ID, which the enrollment hook finds the install by.
-- The integrator renumbers this file.

-- +goose Up

CREATE TABLE hyperv_agent_installs (
    id              uuid PRIMARY KEY,
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    host_device_id  uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    vm_id           text NOT NULL CHECK (vm_id ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'),
    vm_name         text NOT NULL DEFAULT '' CHECK (char_length(vm_name) <= 256),
    os              text NOT NULL CHECK (os IN ('windows', 'linux')),
    state           text NOT NULL CHECK (state IN ('pending', 'preflight', 'starting', 'installing', 'enrolled', 'enrolled_waiting_approval',
                    'enrolled_unverified', 'done', 'failed', 'canceled')),
    operator_id     uuid NOT NULL,
    -- The Hyper-V operation (the journal entry's record) that started the install in the guest.
    operation_id    uuid,
    -- The enrollment token this install minted: use limit 1, one hour. Revoked whenever the install ends.
    token_id        uuid REFERENCES enrollment_tokens (id) ON DELETE SET NULL,
    -- The computer that enrolled with the token, and how sure the link to the VM is.
    device_id       uuid REFERENCES devices (id) ON DELETE SET NULL,
    link_evidence   text CHECK (link_evidence IS NULL OR link_evidence IN ('install_token_unconfirmed', 'install_token_confirmed')),
    failure_code    text CHECK (failure_code IS NULL OR failure_code ~ '^[a-z][a-z0-9_]{0,39}$'),
    -- Only these keys, and never text a guest wrote that is longer than a short sentence. A secret is never a key.
    detail          jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(detail) = 'object'
                    AND detail - ARRAY['step', 'address', 'port', 'hostKeyFingerprint', 'progressKnown', 'enrolledAt', 'cleanupOffered'] = '{}'::jsonb
                    AND pg_column_size(detail) <= 2048),
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    ended_at        timestamptz,
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE,
    CHECK ((state IN ('done', 'failed', 'canceled')) = (ended_at IS NOT NULL))
);

-- One open install per VM in an organization: two hosts, or a clone, cannot both start one.
CREATE UNIQUE INDEX hyperv_agent_installs_one_open_idx ON hyperv_agent_installs (organization_id, vm_id)
    WHERE state IN ('pending', 'preflight', 'starting', 'installing', 'enrolled', 'enrolled_waiting_approval');
CREATE INDEX hyperv_agent_installs_host_idx ON hyperv_agent_installs (host_device_id, vm_id, created_at DESC);
CREATE INDEX hyperv_agent_installs_token_idx ON hyperv_agent_installs (token_id) WHERE token_id IS NOT NULL;
CREATE INDEX hyperv_agent_installs_ended_idx ON hyperv_agent_installs (ended_at) WHERE ended_at IS NOT NULL;

ALTER TABLE hyperv_agent_installs ENABLE ROW LEVEL SECURITY;
ALTER TABLE hyperv_agent_installs FORCE ROW LEVEL SECURITY;
CREATE POLICY hyperv_agent_installs_tenant ON hyperv_agent_installs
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
GRANT SELECT, INSERT, UPDATE, DELETE ON hyperv_agent_installs TO easyrmm_app;

-- +goose Down
DROP TABLE IF EXISTS hyperv_agent_installs;

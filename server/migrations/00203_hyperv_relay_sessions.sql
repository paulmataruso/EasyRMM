-- Hyper-V access, the server relay (ADR-0104, docs/notes/hyperv-access-contract.md section 6): one row per console or guest
-- RDP session, the organization's clipboard choice for guest RDP, the flag that lets a saved host credential open a VM
-- console, and the two new kinds of remote grant. The integrator renumbers this file.

-- +goose Up

-- One row per session. Hashes only: ticket_hash and agent_token_hash are hashes of 256-bit values and become NULL when
-- the value is used, so a row never lets a value be used twice and never holds one. No password, key or token is a column.
CREATE TABLE hyperv_relay_sessions (
    id              uuid PRIMARY KEY,
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    device_id       uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    vm_id           text NOT NULL CHECK (vm_id ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'),
    vm_name         text NOT NULL DEFAULT '' CHECK (char_length(vm_name) <= 256),
    kind            text NOT NULL CHECK (kind IN ('console', 'guest_rdp')),
    state           text NOT NULL CHECK (state IN ('pending', 'open', 'closed')),
    operator_id     uuid NOT NULL,
    web_session_id  uuid NOT NULL,
    grant_id        uuid,
    credential_mode text NOT NULL CHECK (credential_mode IN ('typed', 'saved')),
    purpose         text NOT NULL CHECK (purpose IN ('console', 'guest_rdp')),
    guest_address   text CHECK (guest_address IS NULL OR char_length(guest_address) <= 64),
    guest_port      integer CHECK (guest_port IS NULL OR guest_port BETWEEN 1 AND 65535),
    source_address  text NOT NULL DEFAULT '' CHECK (char_length(source_address) <= 64),
    ticket_hash     bytea,
    agent_token_hash bytea,
    created_at      timestamptz NOT NULL DEFAULT now(),
    last_ping_at    timestamptz,
    opened_at       timestamptz,
    closed_at       timestamptz,
    close_reason    text CHECK (close_reason IS NULL OR close_reason ~ '^[a-z][a-z_]{0,39}$'),
    bytes_in        bigint CHECK (bytes_in IS NULL OR bytes_in >= 0),
    bytes_out       bigint CHECK (bytes_out IS NULL OR bytes_out >= 0),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE,
    CHECK ((state = 'closed') = (closed_at IS NOT NULL)),
    CHECK ((state = 'closed') OR close_reason IS NULL),
    CHECK ((kind = 'console') = (purpose = 'console')),
    CHECK (kind = 'guest_rdp' OR (guest_address IS NULL AND guest_port IS NULL))
);
CREATE INDEX hyperv_relay_sessions_host_idx ON hyperv_relay_sessions (device_id, vm_id) WHERE state <> 'closed';
CREATE INDEX hyperv_relay_sessions_org_idx ON hyperv_relay_sessions (organization_id) WHERE state <> 'closed';
CREATE INDEX hyperv_relay_sessions_operator_idx ON hyperv_relay_sessions (operator_id) WHERE state <> 'closed';
CREATE INDEX hyperv_relay_sessions_web_idx ON hyperv_relay_sessions (web_session_id) WHERE state <> 'closed';
CREATE INDEX hyperv_relay_sessions_closed_idx ON hyperv_relay_sessions (closed_at) WHERE state = 'closed';
CREATE INDEX hyperv_relay_sessions_list_idx ON hyperv_relay_sessions (device_id, created_at DESC);

ALTER TABLE hyperv_relay_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE hyperv_relay_sessions FORCE ROW LEVEL SECURITY;
CREATE POLICY hyperv_relay_sessions_tenant ON hyperv_relay_sessions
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
GRANT SELECT, INSERT, UPDATE, DELETE ON hyperv_relay_sessions TO easyrmm_app;

-- The organization's choices for Hyper-V access. A row exists once an administrator changes one; no row means the default.
-- The guest RDP clipboard is off until an organization turns it on.
CREATE TABLE hyperv_org_settings (
    organization_id     uuid PRIMARY KEY REFERENCES organizations (id) ON DELETE CASCADE,
    guest_rdp_clipboard boolean NOT NULL DEFAULT false,
    updated_by          uuid REFERENCES users (id) ON DELETE SET NULL,
    updated_at          timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE hyperv_org_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE hyperv_org_settings FORCE ROW LEVEL SECURITY;
CREATE POLICY hyperv_org_settings_tenant ON hyperv_org_settings
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')));
GRANT SELECT, INSERT, UPDATE, DELETE ON hyperv_org_settings TO easyrmm_app;

-- A saved host credential opens a VM console only when it is marked so (ADR-0079 as amended by ADR-0104): saved host RDP
-- credentials are never reused for consoles automatically.
ALTER TABLE device_rdp_credentials ADD COLUMN allowed_for_vm_console boolean NOT NULL DEFAULT false;

-- A Hyper-V session creates a remote grant of its own kind, so the saved-credential checks stay as they are.
ALTER TABLE remote_grants DROP CONSTRAINT remote_grants_kind_check;
ALTER TABLE remote_grants ADD CONSTRAINT remote_grants_kind_check
    CHECK (kind IN ('desktop', 'terminal', 'files', 'rdp', 'hyperv_console', 'hyperv_guest_rdp'));

-- +goose Down
DELETE FROM remote_grants WHERE kind IN ('hyperv_console', 'hyperv_guest_rdp');
ALTER TABLE remote_grants DROP CONSTRAINT remote_grants_kind_check;
ALTER TABLE remote_grants ADD CONSTRAINT remote_grants_kind_check
    CHECK (kind IN ('desktop', 'terminal', 'files', 'rdp'));
ALTER TABLE device_rdp_credentials DROP COLUMN allowed_for_vm_console;
DROP TABLE IF EXISTS hyperv_org_settings;
DROP TABLE IF EXISTS hyperv_relay_sessions;

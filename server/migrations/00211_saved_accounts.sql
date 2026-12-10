-- Saved accounts at the organization, site and group levels (Hyper-V simplification). A device's own saved credentials stay
-- in device_rdp_credentials; this table holds the levels above a device, so one account can serve every host or guest
-- below it. Resolution (rdpcreds.Resolve) walks device -> group -> site -> organization and the lowest level wins.
-- Passwords are sealed exactly as device credentials are; the associated data binds the row, level, target, purpose,
-- scope and person. Nothing reads a password back out through the API.

-- +goose Up
CREATE TABLE saved_accounts (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id         uuid,
    group_id        uuid,
    level           text NOT NULL CHECK (level IN ('organization', 'site', 'group')),
    -- host: signs in to a Hyper-V host (a VM console). guest: signs in to a guest or a Windows computer (remote desktop).
    purpose         text NOT NULL CHECK (purpose IN ('host', 'guest')),
    scope           text NOT NULL CHECK (scope IN ('user', 'shared')),
    user_id         uuid REFERENCES users (id) ON DELETE CASCADE,
    label           text NOT NULL CHECK (char_length(label) BETWEEN 1 AND 100),
    domain          text NOT NULL DEFAULT '' CHECK (char_length(domain) <= 255),
    username        text NOT NULL CHECK (char_length(username) BETWEEN 1 AND 255),
    sealed_password text NOT NULL CHECK (char_length(sealed_password) <= 4096),
    created_by      uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    last_used_at    timestamptz,
    rotated_at      timestamptz,
    CHECK ((scope = 'user') = (user_id IS NOT NULL)),
    CHECK ((level = 'organization' AND site_id IS NULL AND group_id IS NULL)
        OR (level = 'site' AND site_id IS NOT NULL AND group_id IS NULL)
        OR (level = 'group' AND site_id IS NOT NULL AND group_id IS NOT NULL)),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE,
    FOREIGN KEY (site_id, group_id) REFERENCES device_groups (site_id, id) ON DELETE CASCADE
);
-- One personal account per level target, purpose and person; one shared per level target and purpose.
CREATE UNIQUE INDEX saved_accounts_user_uq ON saved_accounts (coalesce(group_id, site_id, organization_id), purpose, user_id) WHERE scope = 'user';
CREATE UNIQUE INDEX saved_accounts_shared_uq ON saved_accounts (coalesce(group_id, site_id, organization_id), purpose) WHERE scope = 'shared';
CREATE INDEX saved_accounts_org_idx ON saved_accounts (organization_id);

ALTER TABLE saved_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE saved_accounts FORCE ROW LEVEL SECURITY;
CREATE POLICY saved_accounts_tenant ON saved_accounts
    USING (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
    );

GRANT SELECT, INSERT, UPDATE, DELETE ON saved_accounts TO easyrmm_app;

-- +goose Down
DROP TABLE IF EXISTS saved_accounts;

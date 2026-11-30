-- Software policies (ADR-0028): what to do with a catalog entry, and where.
-- A policy covers an organization, one site, or one device group. Applying it
-- creates software jobs for the devices that need the action.

-- +goose Up
CREATE TABLE software_policies (
    id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id  uuid NOT NULL,
    catalog_entry_id uuid NOT NULL,
    scope            text NOT NULL CHECK (scope IN ('org', 'site', 'group')),
    site_id          uuid,
    group_id         uuid,
    action           text NOT NULL CHECK (action IN ('install', 'remove', 'update')),
    enabled          boolean NOT NULL DEFAULT true,
    created_by       uuid REFERENCES users (id) ON DELETE SET NULL,
    last_applied_at  timestamptz,
    last_applied_by  uuid REFERENCES users (id) ON DELETE SET NULL,
    -- Devices the last apply created jobs for.
    last_applied_devices integer CHECK (last_applied_devices >= 0),
    created_at       timestamptz NOT NULL DEFAULT now(),
    updated_at       timestamptz NOT NULL DEFAULT now(),
    CHECK ((scope = 'org' AND site_id IS NULL AND group_id IS NULL)
        OR (scope = 'site' AND site_id IS NOT NULL AND group_id IS NULL)
        OR (scope = 'group' AND site_id IS NOT NULL AND group_id IS NOT NULL)),
    FOREIGN KEY (organization_id, catalog_entry_id) REFERENCES software_catalog (organization_id, id) ON DELETE CASCADE,
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE,
    FOREIGN KEY (site_id, group_id) REFERENCES device_groups (site_id, id) ON DELETE CASCADE
);
CREATE INDEX software_policies_org_idx ON software_policies (organization_id);
CREATE INDEX software_policies_entry_idx ON software_policies (catalog_entry_id);
CREATE UNIQUE INDEX software_policies_scope_key ON software_policies
    (catalog_entry_id, action, scope, coalesce(site_id, '00000000-0000-0000-0000-000000000000'::uuid),
     coalesce(group_id, '00000000-0000-0000-0000-000000000000'::uuid));
CREATE TRIGGER software_policies_touch BEFORE UPDATE ON software_policies
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

ALTER TABLE software_policies ENABLE ROW LEVEL SECURITY;
ALTER TABLE software_policies FORCE ROW LEVEL SECURITY;
CREATE POLICY software_policies_tenant ON software_policies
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
GRANT SELECT, INSERT, UPDATE, DELETE ON software_policies TO easyrmm_app;

-- +goose Down
DROP TABLE software_policies;

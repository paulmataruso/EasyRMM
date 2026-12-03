-- Custom fields (ADR-0066, slice 6): definitions, shared by every
-- organization or one organization's own, and the values they hold on
-- organizations, sites, contacts and assets. Definitions and values are read
-- with doc.view; values are written with doc.manage at the subject, shared
-- definitions with settings.manage and an organization's own with
-- org.manage, which the server checks. There is no secret type: secrets are
-- slice 7's.

-- +goose Up

ALTER TABLE contacts ADD CONSTRAINT contacts_org_id_key UNIQUE (organization_id, id);

CREATE TABLE custom_field_definitions (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    -- Null for a shared definition, which applies in every organization.
    organization_id uuid REFERENCES organizations (id) ON DELETE CASCADE,
    subject         text NOT NULL CHECK (subject IN ('organization', 'site', 'contact', 'asset')),
    -- Asset kinds the field applies to; empty for all.
    asset_kinds     text[] NOT NULL DEFAULT '{}',
    label           text NOT NULL CHECK (length(label) BETWEEN 1 AND 100),
    key             text NOT NULL CHECK (key ~ '^[a-z][a-z0-9_]{0,49}$'),
    field_type      text NOT NULL CHECK (field_type IN ('text', 'number', 'date', 'boolean', 'choice', 'url')),
    choices         text[] NOT NULL DEFAULT '{}' CHECK (cardinality(choices) <= 50),
    required        boolean NOT NULL DEFAULT false,
    position        integer NOT NULL DEFAULT 0 CHECK (position BETWEEN 0 AND 10000),
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    CHECK (field_type = 'choice' OR cardinality(choices) = 0),
    CHECK (field_type <> 'choice' OR cardinality(choices) >= 1),
    CHECK (subject = 'asset' OR cardinality(asset_kinds) = 0)
);
-- A key is used once per subject among the shared definitions, and once per
-- subject in an organization (a shared key cannot be reused there, which the
-- service checks).
CREATE UNIQUE INDEX custom_field_definitions_shared_key ON custom_field_definitions (subject, key) WHERE organization_id IS NULL;
CREATE UNIQUE INDEX custom_field_definitions_org_key ON custom_field_definitions (organization_id, subject, key) WHERE organization_id IS NOT NULL;
CREATE TRIGGER custom_field_definitions_touch BEFORE UPDATE ON custom_field_definitions
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

-- One value per definition and subject: a column for each kind of subject,
-- each a composite foreign key with the organization, at most one set (none
-- for the organization itself). The value is kept as text in the form the
-- definition's type gives it.
CREATE TABLE custom_field_values (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    field_id        uuid NOT NULL REFERENCES custom_field_definitions (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL,
    site_id         uuid,
    contact_id      uuid,
    asset_id        uuid,
    value           text NOT NULL CHECK (length(value) BETWEEN 1 AND 2000),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    CHECK (num_nonnulls(site_id, contact_id, asset_id) <= 1),
    FOREIGN KEY (organization_id) REFERENCES organizations (id) ON DELETE CASCADE,
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE,
    FOREIGN KEY (organization_id, contact_id) REFERENCES contacts (organization_id, id) ON DELETE CASCADE,
    FOREIGN KEY (organization_id, asset_id) REFERENCES assets (organization_id, id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX custom_field_values_org_key ON custom_field_values (field_id, organization_id)
    WHERE site_id IS NULL AND contact_id IS NULL AND asset_id IS NULL;
CREATE UNIQUE INDEX custom_field_values_site_key ON custom_field_values (field_id, site_id) WHERE site_id IS NOT NULL;
CREATE UNIQUE INDEX custom_field_values_contact_key ON custom_field_values (field_id, contact_id) WHERE contact_id IS NOT NULL;
CREATE UNIQUE INDEX custom_field_values_asset_key ON custom_field_values (field_id, asset_id) WHERE asset_id IS NOT NULL;
CREATE INDEX custom_field_values_org_idx ON custom_field_values (organization_id);
CREATE TRIGGER custom_field_values_touch BEFORE UPDATE ON custom_field_values
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

-- Shared definitions are read by anyone who can see an organization (the
-- service checks doc.view) and written at the platform scope only.
ALTER TABLE custom_field_definitions ENABLE ROW LEVEL SECURITY;
ALTER TABLE custom_field_definitions FORCE ROW LEVEL SECURITY;
CREATE POLICY custom_field_definitions_tenant ON custom_field_definitions
    USING (
        easyrmm_scope_all()
        OR organization_id IS NULL
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR EXISTS (SELECT 1 FROM sites s WHERE s.organization_id = custom_field_definitions.organization_id)
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR (organization_id IS NOT NULL AND organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')))
    );

ALTER TABLE custom_field_values ENABLE ROW LEVEL SECURITY;
ALTER TABLE custom_field_values FORCE ROW LEVEL SECURITY;
CREATE POLICY custom_field_values_tenant ON custom_field_values
    USING (
        easyrmm_scope_all()
        OR (site_id IS NULL AND contact_id IS NULL AND asset_id IS NULL AND organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')))
        OR (site_id IS NOT NULL AND (organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')) OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))))
        OR (contact_id IS NOT NULL AND EXISTS (SELECT 1 FROM contacts c WHERE c.id = custom_field_values.contact_id))
        OR (asset_id IS NOT NULL AND EXISTS (SELECT 1 FROM assets a WHERE a.id = custom_field_values.asset_id))
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR (site_id IS NULL AND contact_id IS NULL AND asset_id IS NULL AND organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')))
        OR (site_id IS NOT NULL AND (organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')) OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))))
        OR (contact_id IS NOT NULL AND EXISTS (SELECT 1 FROM contacts c WHERE c.id = custom_field_values.contact_id AND c.organization_id = custom_field_values.organization_id))
        OR (asset_id IS NOT NULL AND EXISTS (SELECT 1 FROM assets a WHERE a.id = custom_field_values.asset_id AND a.organization_id = custom_field_values.organization_id))
    );

GRANT SELECT, INSERT, UPDATE, DELETE ON custom_field_definitions, custom_field_values TO easyrmm_app;

-- +goose Down
DROP TABLE custom_field_values;
DROP TABLE custom_field_definitions;
ALTER TABLE contacts DROP CONSTRAINT contacts_org_id_key;

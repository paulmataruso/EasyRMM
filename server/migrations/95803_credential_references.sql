-- Password manager references (ADR-0066, slice 1): where a secret is kept, never
-- the secret. At an organization or a site, a name, the manager, the vault or
-- collection, the item's name and ID, an https link that opens the item in the
-- manager, notes; linked to the assets they are for. A reference is found by
-- its name only: the vault, the item and the link are never search terms.

-- +goose Up

CREATE TABLE credential_references (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id         uuid,
    name            text NOT NULL CHECK (length(name) BETWEEN 1 AND 800),
    manager         text NOT NULL CHECK (manager IN ('1password', 'bitwarden', 'dashlane', 'devolutions', 'keeper', 'keepass', 'lastpass', 'passbolt', 'other')),
    -- The manager's name, for "other".
    manager_name    text NOT NULL DEFAULT '' CHECK (length(manager_name) <= 400 AND ((manager = 'other') = (manager_name <> ''))),
    vault           text NOT NULL DEFAULT '' CHECK (length(vault) <= 800),
    item_name       text NOT NULL DEFAULT '' CHECK (length(item_name) <= 800),
    item_id         text NOT NULL DEFAULT '' CHECK (length(item_id) <= 400),
    url             text NOT NULL DEFAULT '' CHECK (length(url) <= 2000 AND (url = '' OR url LIKE 'https://%')),
    notes           text NOT NULL DEFAULT '' CHECK (length(notes) <= 2000),
    created_by      text NOT NULL DEFAULT '',
    updated_by      text NOT NULL DEFAULT '',
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    UNIQUE (organization_id, id),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE
);
CREATE INDEX credential_references_org_idx ON credential_references (organization_id, lower(name));
CREATE INDEX credential_references_site_idx ON credential_references (site_id, lower(name)) WHERE site_id IS NOT NULL;

CREATE TRIGGER credential_references_touch BEFORE UPDATE ON credential_references
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

-- The assets a reference is for, each through the organization, so that a
-- reference cannot name another organization's asset.
CREATE TABLE credential_reference_assets (
    reference_id    uuid NOT NULL,
    asset_id        uuid NOT NULL,
    organization_id uuid NOT NULL,
    PRIMARY KEY (reference_id, asset_id),
    FOREIGN KEY (organization_id, reference_id) REFERENCES credential_references (organization_id, id) ON DELETE CASCADE,
    FOREIGN KEY (organization_id, asset_id) REFERENCES assets (organization_id, id) ON DELETE CASCADE
);
CREATE INDEX credential_reference_assets_asset_idx ON credential_reference_assets (asset_id);

-- A reference is a subject of search terms, by its name.
ALTER TABLE doc_search_terms ADD COLUMN reference_id uuid REFERENCES credential_references (id) ON DELETE CASCADE;
ALTER TABLE doc_search_terms DROP CONSTRAINT doc_search_terms_subject_check;
ALTER TABLE doc_search_terms ADD CONSTRAINT doc_search_terms_subject_check CHECK (num_nonnulls(page_id, credential_id, custom_field_value_id, reference_id) = 1);
CREATE INDEX doc_search_terms_reference_idx ON doc_search_terms (reference_id) WHERE reference_id IS NOT NULL;

ALTER TABLE credential_references ENABLE ROW LEVEL SECURITY;
ALTER TABLE credential_references FORCE ROW LEVEL SECURITY;
CREATE POLICY credential_references_tenant ON credential_references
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

ALTER TABLE credential_reference_assets ENABLE ROW LEVEL SECURITY;
ALTER TABLE credential_reference_assets FORCE ROW LEVEL SECURITY;
CREATE POLICY credential_reference_assets_tenant ON credential_reference_assets
    USING (easyrmm_scope_all() OR (EXISTS (SELECT 1 FROM credential_references r WHERE r.id = reference_id)
        AND EXISTS (SELECT 1 FROM assets a WHERE a.id = asset_id)))
    WITH CHECK (easyrmm_scope_all() OR (EXISTS (SELECT 1 FROM credential_references r WHERE r.id = reference_id AND r.organization_id = credential_reference_assets.organization_id)
        AND EXISTS (SELECT 1 FROM assets a WHERE a.id = asset_id AND a.organization_id = credential_reference_assets.organization_id)));

GRANT SELECT, INSERT, UPDATE, DELETE ON credential_references TO easyrmm_app;
GRANT SELECT, INSERT, DELETE ON credential_reference_assets TO easyrmm_app;

-- +goose Down

DELETE FROM doc_search_terms WHERE reference_id IS NOT NULL;
ALTER TABLE doc_search_terms DROP CONSTRAINT doc_search_terms_subject_check;
ALTER TABLE doc_search_terms DROP COLUMN reference_id;
ALTER TABLE doc_search_terms ADD CONSTRAINT doc_search_terms_subject_check CHECK (num_nonnulls(page_id, credential_id, custom_field_value_id) = 1);
DROP TABLE credential_reference_assets;
DROP TABLE credential_references;

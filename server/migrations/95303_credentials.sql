-- Stored credentials (ADR-0066, slice 7). The record (a name, a kind, the
-- username, an address, notes, links) lives here; the secret is sealed to the
-- organization's credential key, a key pair of its own that the keystore
-- holds beside the one that opens recovery keys, and only its ciphertext is
-- kept. A database dump, with or without .env, opens nothing. Revealing a
-- secret is the keystore's read, with step-up and an audit record.

-- +goose Up

ALTER TABLE keystore_org_keys DROP CONSTRAINT keystore_org_keys_purpose_check;
ALTER TABLE keystore_org_keys ADD CONSTRAINT keystore_org_keys_purpose_check CHECK (purpose IN ('escrow', 'service', 'credential'));
ALTER TABLE keystore_org_keys DROP CONSTRAINT keystore_org_keys_check;
ALTER TABLE keystore_org_keys ADD CONSTRAINT keystore_org_keys_check CHECK ((purpose IN ('escrow', 'credential')) = (public_key IS NOT NULL));

CREATE TABLE credentials (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id         uuid,
    name            text NOT NULL CHECK (length(name) BETWEEN 1 AND 800),
    kind            text NOT NULL CHECK (kind IN ('login', 'licence_key', 'wifi_key', 'other')),
    username        text NOT NULL DEFAULT '' CHECK (length(username) <= 800),
    url             text NOT NULL DEFAULT '' CHECK (length(url) <= 2000),
    notes           text NOT NULL DEFAULT '' CHECK (length(notes) <= 2000),
    created_by      text NOT NULL DEFAULT '',
    updated_by      text NOT NULL DEFAULT '',
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    -- When the secret was last written; null until one is.
    secret_set_at   timestamptz,
    UNIQUE (organization_id, id),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE
);
CREATE INDEX credentials_org_idx ON credentials (organization_id, lower(name));
CREATE INDEX credentials_site_idx ON credentials (site_id, lower(name)) WHERE site_id IS NOT NULL;

-- The sealed secret: an HPKE record (RFC 9180) that only the keystore opens,
-- with the ID of the organization key it was sealed to. Never a column of the
-- table above, and never read but to reveal.
CREATE TABLE credential_secrets (
    credential_id   uuid PRIMARY KEY REFERENCES credentials (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL,
    key_id          uuid NOT NULL REFERENCES keystore_org_keys (id),
    enc             bytea NOT NULL CHECK (octet_length(enc) = 32),
    ciphertext      bytea NOT NULL CHECK (octet_length(ciphertext) BETWEEN 17 AND 1100),
    set_at          timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (organization_id, credential_id) REFERENCES credentials (organization_id, id) ON DELETE CASCADE
);

-- A credential is linked to assets and pages, which tell a technician where
-- it is used.
CREATE TABLE credential_links (
    credential_id   uuid NOT NULL,
    organization_id uuid NOT NULL,
    asset_id        uuid,
    page_id         uuid,
    CHECK (num_nonnulls(asset_id, page_id) = 1),
    FOREIGN KEY (organization_id, credential_id) REFERENCES credentials (organization_id, id) ON DELETE CASCADE,
    FOREIGN KEY (organization_id, asset_id) REFERENCES assets (organization_id, id) ON DELETE CASCADE,
    FOREIGN KEY (organization_id, page_id) REFERENCES doc_pages (organization_id, id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX credential_links_asset_key ON credential_links (credential_id, asset_id) WHERE asset_id IS NOT NULL;
CREATE UNIQUE INDEX credential_links_page_key ON credential_links (credential_id, page_id) WHERE page_id IS NOT NULL;
CREATE INDEX credential_links_asset_idx ON credential_links (asset_id) WHERE asset_id IS NOT NULL;
CREATE INDEX credential_links_page_idx ON credential_links (page_id) WHERE page_id IS NOT NULL;

-- The reads that succeeded, for the limits per person and per organization;
-- written in the transaction that writes the audit record.
CREATE TABLE credential_reads (
    id              bigserial PRIMARY KEY,
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    user_id         uuid NOT NULL,
    at              timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX credential_reads_user_idx ON credential_reads (user_id, at);
CREATE INDEX credential_reads_org_idx ON credential_reads (organization_id, at);

-- Terms for search: a credential is found by its name, never by its
-- username or its secret.
ALTER TABLE doc_search_terms ADD COLUMN credential_id uuid REFERENCES credentials (id) ON DELETE CASCADE;
ALTER TABLE doc_search_terms DROP CONSTRAINT doc_search_terms_page_id_check;
ALTER TABLE doc_search_terms ADD CONSTRAINT doc_search_terms_subject_check CHECK (num_nonnulls(page_id, credential_id) = 1);
CREATE INDEX doc_search_terms_credential_idx ON doc_search_terms (credential_id) WHERE credential_id IS NOT NULL;

CREATE TRIGGER credentials_touch BEFORE UPDATE ON credentials
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

ALTER TABLE credentials ENABLE ROW LEVEL SECURITY;
ALTER TABLE credentials FORCE ROW LEVEL SECURITY;
CREATE POLICY credentials_tenant ON credentials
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

ALTER TABLE credential_secrets ENABLE ROW LEVEL SECURITY;
ALTER TABLE credential_secrets FORCE ROW LEVEL SECURITY;
CREATE POLICY credential_secrets_tenant ON credential_secrets
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM credentials c WHERE c.id = credential_id))
    WITH CHECK (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM credentials c WHERE c.id = credential_id AND c.organization_id = credential_secrets.organization_id));

-- A link to a restricted page is not seen by anyone who cannot see the page.
ALTER TABLE credential_links ENABLE ROW LEVEL SECURITY;
ALTER TABLE credential_links FORCE ROW LEVEL SECURITY;
CREATE POLICY credential_links_tenant ON credential_links
    USING (
        easyrmm_scope_all()
        OR (EXISTS (SELECT 1 FROM credentials c WHERE c.id = credential_id)
            AND (page_id IS NULL OR EXISTS (SELECT 1 FROM doc_pages p WHERE p.id = page_id))
            AND (asset_id IS NULL OR EXISTS (SELECT 1 FROM assets a WHERE a.id = asset_id)))
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR (EXISTS (SELECT 1 FROM credentials c WHERE c.id = credential_id AND c.organization_id = credential_links.organization_id)
            AND (page_id IS NULL OR EXISTS (SELECT 1 FROM doc_pages p WHERE p.id = page_id))
            AND (asset_id IS NULL OR EXISTS (SELECT 1 FROM assets a WHERE a.id = asset_id)))
    );

ALTER TABLE credential_reads ENABLE ROW LEVEL SECURITY;
ALTER TABLE credential_reads FORCE ROW LEVEL SECURITY;
CREATE POLICY credential_reads_system ON credential_reads USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());

GRANT SELECT, INSERT, UPDATE, DELETE ON credentials, credential_secrets, credential_links TO easyrmm_app;
GRANT SELECT, INSERT, DELETE ON credential_reads TO easyrmm_app;
GRANT USAGE ON SEQUENCE credential_reads_id_seq TO easyrmm_app;

-- +goose Down
DROP INDEX doc_search_terms_credential_idx;
ALTER TABLE doc_search_terms DROP CONSTRAINT doc_search_terms_subject_check;
ALTER TABLE doc_search_terms DROP COLUMN credential_id;
ALTER TABLE doc_search_terms ADD CONSTRAINT doc_search_terms_page_id_check CHECK (num_nonnulls(page_id) = 1);
DROP TABLE credential_reads;
DROP TABLE credential_links;
DROP TABLE credential_secrets;
DROP TABLE credentials;
ALTER TABLE keystore_org_keys DROP CONSTRAINT keystore_org_keys_check;
ALTER TABLE keystore_org_keys ADD CONSTRAINT keystore_org_keys_check CHECK ((purpose = 'escrow') = (public_key IS NOT NULL));
ALTER TABLE keystore_org_keys DROP CONSTRAINT keystore_org_keys_purpose_check;
ALTER TABLE keystore_org_keys ADD CONSTRAINT keystore_org_keys_purpose_check CHECK (purpose IN ('escrow', 'service'));

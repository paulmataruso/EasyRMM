-- The organization's SSH key library (package S2b of the firewall, SSH and AD CS plan, section 4.4): the public side
-- of each key an organization keeps. The private half, when there is one, is a keystore credential of kind ssh_key,
-- sealed at once; nothing here ever holds private key text.

-- +goose Up

CREATE TABLE ssh_library_keys (
    id                 uuid PRIMARY KEY,
    organization_id    uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    name               text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 80),
    key_type           text NOT NULL CHECK (key_type IN ('ed25519', 'ecdsa', 'rsa')),
    bits               integer NOT NULL CHECK (bits BETWEEN 256 AND 16384),
    fingerprint_sha256 text NOT NULL CHECK (fingerprint_sha256 ~ '^SHA256:[A-Za-z0-9+/]{43}$'),
    -- "type base64", no options, no comment.
    public_key         text NOT NULL CHECK (char_length(public_key) BETWEEN 20 AND 4096),
    comment            text NOT NULL DEFAULT '' CHECK (char_length(comment) <= 80),
    -- generated here or imported.
    origin             text NOT NULL CHECK (origin IN ('generated', 'imported')),
    -- The sealed private half. NULL for a public-only key, and after the credential is deleted elsewhere.
    credential_id      uuid UNIQUE REFERENCES credentials (id) ON DELETE SET NULL,
    created_by         text NOT NULL DEFAULT '',
    created_at         timestamptz NOT NULL DEFAULT now(),
    updated_at         timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX ssh_library_keys_fingerprint ON ssh_library_keys (organization_id, fingerprint_sha256);
CREATE UNIQUE INDEX ssh_library_keys_name ON ssh_library_keys (organization_id, lower(name));

CREATE TRIGGER ssh_library_keys_touch BEFORE UPDATE ON ssh_library_keys
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

ALTER TABLE ssh_library_keys ENABLE ROW LEVEL SECURITY;
ALTER TABLE ssh_library_keys FORCE ROW LEVEL SECURITY;
CREATE POLICY ssh_library_keys_tenant ON ssh_library_keys
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')));
GRANT SELECT, INSERT, UPDATE, DELETE ON ssh_library_keys TO easyrmm_app;

-- +goose Down
DROP TABLE ssh_library_keys;

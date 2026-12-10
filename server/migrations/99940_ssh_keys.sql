-- The Linux SSH module's keys (package S2a of the firewall, SSH and AD CS plan, section 4.7): the public record of every
-- host key and user key pair EasyRMM backed up, versioned so that a regenerated key adds a row and marks the old one
-- superseded. The private half is a keystore credential (kinds ssh_host_key and ssh_key), sealed on the computer; nothing
-- here ever holds private key text. The organization's key library keeps its own table (99700, ssh_library_keys).
--
-- The module name and the job kind of the module's keep, revert and status jobs are in 00201.

-- +goose Up

CREATE TABLE ssh_keys (
    id                 uuid PRIMARY KEY,
    organization_id    uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id            uuid NOT NULL REFERENCES sites (id) ON DELETE CASCADE,
    -- The computer, kept by name after it is deleted: the key outlives it (a rebuilt server restores from it).
    device_id          uuid REFERENCES devices (id) ON DELETE SET NULL,
    device_name        text NOT NULL DEFAULT '' CHECK (char_length(device_name) <= 253),
    -- host: an sshd host key. user: a key pair in a user's ~/.ssh. library: reserved for the organization's library.
    kind               text NOT NULL CHECK (kind IN ('library', 'host', 'user')),
    credential_id      uuid REFERENCES credentials (id) ON DELETE SET NULL,
    name               text NOT NULL DEFAULT '' CHECK (char_length(name) <= 80),
    key_type           text NOT NULL CHECK (key_type IN ('ed25519', 'ecdsa', 'rsa')),
    bits               integer NOT NULL DEFAULT 0 CHECK (bits BETWEEN 0 AND 16384),
    fingerprint_sha256 text NOT NULL CHECK (fingerprint_sha256 ~ '^SHA256:[A-Za-z0-9+/]{43}$'),
    -- "type base64", no options.
    public_key         text NOT NULL CHECK (char_length(public_key) BETWEEN 20 AND 4096),
    comment            text NOT NULL DEFAULT '' CHECK (char_length(comment) <= 80),
    linux_user         text NOT NULL DEFAULT '' CHECK (char_length(linux_user) <= 64),
    path               text NOT NULL DEFAULT '' CHECK (char_length(path) <= 512),
    -- backup (taken from the computer), generated (made by EasyRMM on it), regenerated, restored.
    origin             text NOT NULL CHECK (origin IN ('backup', 'generated', 'regenerated', 'restored')),
    -- Set when a later key took the same path on the same computer; the row and its credential stay.
    superseded_at      timestamptz,
    created_by         text NOT NULL DEFAULT '',
    created_at         timestamptz NOT NULL DEFAULT now()
);
-- Versioned: the same key at the same path on the same computer is one row; a new key at that path is another.
CREATE UNIQUE INDEX ssh_keys_device_path_fp ON ssh_keys (device_id, path, fingerprint_sha256) WHERE device_id IS NOT NULL;
CREATE UNIQUE INDEX ssh_keys_library_fp ON ssh_keys (organization_id, fingerprint_sha256) WHERE kind = 'library';
CREATE INDEX ssh_keys_device ON ssh_keys (device_id, created_at DESC);
CREATE INDEX ssh_keys_fingerprint ON ssh_keys (organization_id, fingerprint_sha256);

ALTER TABLE ssh_keys ENABLE ROW LEVEL SECURITY;
ALTER TABLE ssh_keys FORCE ROW LEVEL SECURITY;
-- By organization and site, not through the device: the row outlives it.
CREATE POLICY ssh_keys_read ON ssh_keys FOR SELECT
    USING (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    );
CREATE POLICY ssh_keys_write ON ssh_keys FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON ssh_keys TO easyrmm_app;

-- +goose Down
DROP TABLE ssh_keys;

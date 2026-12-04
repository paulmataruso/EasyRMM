-- Management controllers read over Redfish (ADR-0098): a credential kind for
-- the controller's account, the site's nominated reader, and the list of
-- controllers (BMCs). A BMC is linked to a device, or stands alone as a
-- "server hardware" record; its last reading is kept on its row, so a
-- standalone record has something to show. The account's secret is a sealed
-- credential of kind bmc, never a column here.

-- +goose Up

ALTER TABLE credentials DROP CONSTRAINT credentials_kind_check;
ALTER TABLE credentials ADD CONSTRAINT credentials_kind_check CHECK (kind IN ('login', 'licence_key', 'wifi_key', 'bmc', 'other'));

-- The computer whose agent reads the site's controllers. Cleared when the
-- device goes.
ALTER TABLE sites ADD COLUMN bmc_reader_device_id uuid REFERENCES devices (id) ON DELETE SET NULL;

CREATE TABLE bmcs (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    name            text NOT NULL CHECK (length(name) BETWEEN 1 AND 200),
    -- host or host:port of the controller's HTTPS interface.
    address         text NOT NULL CHECK (length(address) BETWEEN 1 AND 300),
    -- The credential of kind bmc that holds the account. A credential in use
    -- is not deleted.
    credential_id   uuid NOT NULL REFERENCES credentials (id) ON DELETE RESTRICT,
    -- The device the controller belongs to; null for a standalone record.
    device_id       uuid REFERENCES devices (id) ON DELETE SET NULL,
    -- The pinned certificate (SHA-256, lower-case hex): set by the first
    -- reading, cleared by a person. seen_sha256 is the last one presented.
    pin_sha256      text NOT NULL DEFAULT '' CHECK (pin_sha256 ~ '^([0-9a-f]{64})?$'),
    seen_sha256     text NOT NULL DEFAULT '' CHECK (seen_sha256 ~ '^([0-9a-f]{64})?$'),
    -- The last reading: its state (read, unknown, ...), the reason and detail
    -- when it was not read, the controller's own facts, and the judged items
    -- and log entries as the console shows them.
    last_read_at    timestamptz,
    last_state      text NOT NULL DEFAULT '' CHECK (length(last_state) <= 32),
    last_reason     text NOT NULL DEFAULT '' CHECK (length(last_reason) <= 64),
    last_detail     text NOT NULL DEFAULT '' CHECK (length(last_detail) <= 500),
    last_model      text NOT NULL DEFAULT '' CHECK (length(last_model) <= 200),
    last_power      text NOT NULL DEFAULT '' CHECK (length(last_power) <= 32),
    last_health     text NOT NULL DEFAULT '' CHECK (length(last_health) <= 32),
    last_items      jsonb NOT NULL DEFAULT '[]',
    last_events     jsonb NOT NULL DEFAULT '[]',
    created_by      text NOT NULL DEFAULT '',
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX bmcs_site_name_key ON bmcs (site_id, lower(name));
CREATE UNIQUE INDEX bmcs_device_key ON bmcs (device_id) WHERE device_id IS NOT NULL;
CREATE INDEX bmcs_credential_idx ON bmcs (credential_id);

CREATE TRIGGER bmcs_touch BEFORE UPDATE ON bmcs
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

ALTER TABLE bmcs ENABLE ROW LEVEL SECURITY;
ALTER TABLE bmcs FORCE ROW LEVEL SECURITY;
CREATE POLICY bmcs_tenant ON bmcs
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
GRANT SELECT, INSERT, UPDATE, DELETE ON bmcs TO easyrmm_app;

-- +goose Down
DROP TABLE bmcs;
ALTER TABLE sites DROP COLUMN bmc_reader_device_id;
DELETE FROM credentials WHERE kind = 'bmc';
ALTER TABLE credentials DROP CONSTRAINT credentials_kind_check;
ALTER TABLE credentials ADD CONSTRAINT credentials_kind_check CHECK (kind IN ('login', 'licence_key', 'wifi_key', 'other'));

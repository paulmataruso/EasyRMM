-- +goose Up
-- The fleet encryption report and its history (ADR-0081, amended 2026-12-12).
-- No column here holds a key: the method and protector types are words, the
-- history is a line per change.

ALTER TABLE device_encrypted_volumes
    ADD COLUMN method         text  NOT NULL DEFAULT '' CHECK (length(method) <= 32),
    ADD COLUMN protection     text  NOT NULL DEFAULT '' CHECK (protection IN ('', 'on', 'off')),
    ADD COLUMN protector_kinds jsonb NOT NULL DEFAULT '[]'::jsonb
        CHECK (jsonb_typeof(protector_kinds) = 'array' AND octet_length(protector_kinds::text) <= 1024);

-- One line per change of a volume's encryption: it appeared, its state, method
-- or protection changed, a recovery key was rotated, a person asked for one,
-- or it is gone. Written when the agent's report differs from the last one, and
-- by the rotations; kept for a year.
CREATE TABLE device_encryption_events (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id         uuid NOT NULL REFERENCES sites (id) ON DELETE CASCADE,
    device_id       uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    volume_id       text NOT NULL CHECK (length(volume_id) BETWEEN 1 AND 128),
    kind            text NOT NULL CHECK (kind IN ('bitlocker', 'luks')),
    mount           text NOT NULL DEFAULT '' CHECK (length(mount) <= 64),
    event           text NOT NULL CHECK (event IN ('appeared', 'changed', 'rotated', 'rotation_requested', 'removed')),
    detail          text NOT NULL DEFAULT '' CHECK (length(detail) <= 400),
    occurred_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX device_encryption_events_device_idx ON device_encryption_events (device_id, occurred_at DESC);
CREATE INDEX device_encryption_events_org_idx ON device_encryption_events (organization_id, occurred_at DESC);

ALTER TABLE device_encryption_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE device_encryption_events FORCE ROW LEVEL SECURITY;
CREATE POLICY device_encryption_events_read ON device_encryption_events FOR SELECT
    USING (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    );
CREATE POLICY device_encryption_events_write ON device_encryption_events FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON device_encryption_events TO easyrmm_app;

-- +goose Down
DROP TABLE device_encryption_events;
ALTER TABLE device_encrypted_volumes DROP COLUMN protector_kinds, DROP COLUMN protection, DROP COLUMN method;

-- Device changes (package CH of the firewall, SSH and AD CS plan, section 2.5): one open, revertible change per
-- computer, across modules. The host is the authority (its own record and lock); this table is the server's early
-- gate and the console's view of the host's record.

-- +goose Up

CREATE TABLE device_changes (
    id              uuid PRIMARY KEY,
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id         uuid NOT NULL REFERENCES sites (id) ON DELETE CASCADE,
    device_id       uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    module          text NOT NULL CHECK (module ~ '^[a-z][a-z0-9_]{0,39}$'),
    -- manual: a person keeps it. roundtrip: kept once the agent has run the keep job (a change that can only cut the agent).
    kind            text NOT NULL CHECK (kind IN ('manual', 'roundtrip')),
    status          text NOT NULL CHECK (status IN ('previewed', 'armed', 'kept', 'reverting', 'reverted', 'revert_failed', 'refused', 'undone', 'unknown')),
    spec            jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(spec) = 'object'),
    spec_sha        text NOT NULL DEFAULT '',
    preview         jsonb,
    previewed_at    timestamptz,
    apply_job_id    uuid REFERENCES jobs (id) ON DELETE SET NULL,
    keep_job_id     uuid REFERENCES jobs (id) ON DELETE SET NULL,
    window_seconds  integer NOT NULL DEFAULT 600 CHECK (window_seconds BETWEEN 60 AND 1800),
    armed_at        timestamptz,
    -- The host's deadline (its record, UTC), once it has reported.
    host_deadline   timestamptz,
    host_state      jsonb,
    -- When the server next reads the host's record, and whether a round trip change is waiting for its keep job.
    next_check_at   timestamptz,
    keep_due        boolean NOT NULL DEFAULT false,
    already_reverted boolean NOT NULL DEFAULT false,
    created_by      uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    kept_by         uuid REFERENCES users (id) ON DELETE SET NULL,
    kept_at         timestamptz,
    closed_at       timestamptz
);
-- One open change per computer, whatever the module.
CREATE UNIQUE INDEX device_changes_one_open ON device_changes (device_id) WHERE status IN ('armed', 'reverting');
CREATE INDEX device_changes_device ON device_changes (device_id, created_at DESC);
CREATE INDEX device_changes_due ON device_changes (next_check_at) WHERE status IN ('armed', 'reverting');

ALTER TABLE device_changes ENABLE ROW LEVEL SECURITY;
ALTER TABLE device_changes FORCE ROW LEVEL SECURITY;
-- Seen and opened through the device, whose own policy decides; settled with the system scope.
CREATE POLICY device_changes_read ON device_changes FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
CREATE POLICY device_changes_insert ON device_changes FOR INSERT
    WITH CHECK (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id
                                               AND d.organization_id = device_changes.organization_id AND d.site_id = device_changes.site_id));
CREATE POLICY device_changes_update ON device_changes FOR UPDATE
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id))
    WITH CHECK (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
GRANT SELECT, INSERT, UPDATE ON device_changes TO easyrmm_app;

-- +goose Down
DROP TABLE device_changes;

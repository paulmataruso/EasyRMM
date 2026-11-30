-- Inventory history: what changed on a device, and when. Each inventory
-- upload is compared with the one before it and only the differences are
-- stored: one row per field that changed. Read through the device, whose own
-- policy decides; written with the system scope only.

-- +goose Up
CREATE TABLE inventory_snapshots (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    device_id   uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    snapshot_at timestamptz NOT NULL DEFAULT now(),
    category    text NOT NULL CHECK (category IN ('hardware', 'software', 'os', 'network')),
    field_name  text NOT NULL CHECK (length(field_name) <= 600),
    -- NULL: the field did not exist before (added) or no longer exists (removed).
    old_value   text CHECK (length(old_value) <= 1000),
    new_value   text CHECK (length(new_value) <= 1000)
);
CREATE INDEX inventory_snapshots_device_idx ON inventory_snapshots (device_id, snapshot_at DESC, id DESC);
CREATE INDEX inventory_snapshots_at_idx ON inventory_snapshots (snapshot_at);

ALTER TABLE inventory_snapshots ENABLE ROW LEVEL SECURITY;
ALTER TABLE inventory_snapshots FORCE ROW LEVEL SECURITY;
CREATE POLICY inventory_snapshots_read ON inventory_snapshots FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
CREATE POLICY inventory_snapshots_insert ON inventory_snapshots FOR INSERT WITH CHECK (easyrmm_scope_all());
CREATE POLICY inventory_snapshots_delete ON inventory_snapshots FOR DELETE USING (easyrmm_scope_all());
GRANT SELECT, INSERT, DELETE ON inventory_snapshots TO easyrmm_app;

-- +goose Down
DROP TABLE IF EXISTS inventory_snapshots;

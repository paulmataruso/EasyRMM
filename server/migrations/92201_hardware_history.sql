-- Hardware history, power supplies, the management controller and "read now"
-- (ADR-0065, slices 6 to 8): the kinds a device's hardware items may be, a
-- history of the numbers worth charting (a battery's wear, memory error
-- counts, temperatures) and a request for an immediate reading.

-- +goose Up

ALTER TABLE device_hardware_items DROP CONSTRAINT device_hardware_items_kind_check;
ALTER TABLE device_hardware_items ADD CONSTRAINT device_hardware_items_kind_check
    CHECK (kind IN ('memory', 'memory_module', 'board', 'battery', 'memory_errors', 'whea', 'sensor', 'raid', 'psu', 'controller'));

-- One row per thing per reading, at most one an hour, kept for
-- EASYRMM_METRICS_RETENTION; then one row per thing per UTC day (daily, at the
-- day's start) with the day's worst state and its highest number, for
-- EASYRMM_HARDWARE_RETENTION, as the disks' samples are.
CREATE TABLE device_hardware_item_samples (
    device_id uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    kind      text NOT NULL CHECK (kind IN ('battery', 'memory_errors', 'whea', 'sensor')),
    item_key  text NOT NULL CHECK (length(item_key) <= 200),
    at        timestamptz NOT NULL,
    daily     boolean NOT NULL DEFAULT false,
    state     text NOT NULL CHECK (state IN ('healthy', 'warning', 'failing', 'unknown', 'unsupported', 'unavailable', 'reported')),
    metric    double precision NOT NULL,
    PRIMARY KEY (device_id, kind, item_key, at)
);
CREATE INDEX device_hardware_item_samples_at_idx ON device_hardware_item_samples USING brin (at);

ALTER TABLE device_hardware_item_samples ENABLE ROW LEVEL SECURITY;
ALTER TABLE device_hardware_item_samples FORCE ROW LEVEL SECURITY;
CREATE POLICY device_hardware_item_samples_read ON device_hardware_item_samples FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
CREATE POLICY device_hardware_item_samples_insert ON device_hardware_item_samples FOR INSERT WITH CHECK (easyrmm_scope_all());
CREATE POLICY device_hardware_item_samples_delete ON device_hardware_item_samples FOR DELETE USING (easyrmm_scope_all());
GRANT SELECT, INSERT, DELETE ON device_hardware_item_samples TO easyrmm_app;

-- "Read now": a person asks for a reading, the device's next heartbeat answer
-- carries it to the agent once, and the agent reads at once. requested_at is
-- also what keeps a reading to one in 5 minutes.
CREATE TABLE device_hardware_read_requests (
    device_id    uuid PRIMARY KEY REFERENCES devices (id) ON DELETE CASCADE,
    requested_at timestamptz NOT NULL,
    delivered_at timestamptz
);
ALTER TABLE device_hardware_read_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE device_hardware_read_requests FORCE ROW LEVEL SECURITY;
CREATE POLICY device_hardware_read_requests_read ON device_hardware_read_requests FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
CREATE POLICY device_hardware_read_requests_write ON device_hardware_read_requests FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON device_hardware_read_requests TO easyrmm_app;

-- +goose Down
DROP TABLE device_hardware_read_requests;
DROP TABLE device_hardware_item_samples;
DELETE FROM device_hardware_items WHERE kind IN ('psu', 'controller');
ALTER TABLE device_hardware_items DROP CONSTRAINT device_hardware_items_kind_check;
ALTER TABLE device_hardware_items ADD CONSTRAINT device_hardware_items_kind_check
    CHECK (kind IN ('memory', 'memory_module', 'board', 'battery', 'memory_errors', 'whea', 'sensor', 'raid'));

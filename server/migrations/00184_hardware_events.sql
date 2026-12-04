-- Hardware events (ADR-0098): the entries of a server's management controller's
-- System Event Log, read over Redfish, kept on the server's device record. The
-- log's own entry id is kept once per device and source, so reading the log
-- again adds only what is new.

-- +goose Up

CREATE TABLE device_hardware_events (
    device_id   uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    source      text NOT NULL CHECK (source IN ('redfish')),
    entry_id    text NOT NULL CHECK (length(entry_id) BETWEEN 1 AND 128),
    severity    text NOT NULL CHECK (severity IN ('ok', 'warning', 'critical', 'unknown')),
    created_at  timestamptz NOT NULL,
    code        text NOT NULL CHECK (length(code) <= 200),
    message     text NOT NULL CHECK (length(message) <= 500),
    received_at timestamptz NOT NULL,
    PRIMARY KEY (device_id, source, entry_id)
);
CREATE INDEX device_hardware_events_recent ON device_hardware_events (device_id, created_at DESC);

ALTER TABLE device_hardware_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE device_hardware_events FORCE ROW LEVEL SECURITY;
CREATE POLICY device_hardware_events_read ON device_hardware_events FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
CREATE POLICY device_hardware_events_write ON device_hardware_events FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON device_hardware_events TO easyrmm_app;

-- +goose Down
DROP TABLE device_hardware_events;

-- Recent deliveries of a syslog destination (ADR-0060, Forwarding): what the
-- forwarder sent, or failed to send, and the test messages. The last 50 of a
-- destination are kept. Like the destinations, only system-scope transactions
-- see a row; the service decides who may see which.

-- +goose Up
CREATE TABLE syslog_deliveries (
    id             bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    destination_id uuid NOT NULL REFERENCES syslog_destinations (id) ON DELETE CASCADE,
    at             timestamptz NOT NULL DEFAULT now(),
    kind           text NOT NULL CHECK (kind IN ('test', 'audit', 'logs')),
    ok             boolean NOT NULL,
    events         integer NOT NULL DEFAULT 0 CHECK (events >= 0),
    message        text NOT NULL DEFAULT '' CHECK (length(message) <= 1000)
);
CREATE INDEX syslog_deliveries_destination ON syslog_deliveries (destination_id, id DESC);
ALTER TABLE syslog_deliveries ENABLE ROW LEVEL SECURITY;
ALTER TABLE syslog_deliveries FORCE ROW LEVEL SECURITY;
CREATE POLICY syslog_deliveries_system ON syslog_deliveries TO easyrmm_app
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
CREATE POLICY syslog_deliveries_owner ON syslog_deliveries TO easyrmm_owner USING (true) WITH CHECK (true);
GRANT SELECT, INSERT, DELETE ON syslog_deliveries TO easyrmm_app;

-- +goose Down
DROP TABLE syslog_deliveries;

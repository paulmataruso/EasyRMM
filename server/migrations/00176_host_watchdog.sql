-- The host watchdog's side in the console (ADR-0097): the settings (which
-- actions are on, the heartbeat address) and the events the watchdog on the
-- host reports. Both are the deployment's, not an organization's: system
-- scope only.

-- +goose Up

CREATE TABLE host_watchdog_settings (
    id                    boolean PRIMARY KEY DEFAULT true CHECK (id),
    restart_enabled       boolean NOT NULL DEFAULT true,
    reboot_enabled        boolean NOT NULL DEFAULT true,
    check_enabled         boolean NOT NULL DEFAULT true,
    -- The dead man's switch address, sealed: it can carry a secret.
    heartbeat_url_sealed  text,
    heartbeat_host        text NOT NULL DEFAULT '',
    updated_at            timestamptz NOT NULL DEFAULT now(),
    updated_by            text NOT NULL DEFAULT ''
);
INSERT INTO host_watchdog_settings (id) VALUES (true);

CREATE TABLE host_watchdog_events (
    id               bigserial PRIMARY KEY,
    -- The ID the watchdog gave the event: one row for each, however often the
    -- status file is read.
    event_uid        text NOT NULL UNIQUE CHECK (length(event_uid) BETWEEN 1 AND 200),
    occurred_at      timestamptz NOT NULL,
    kind             text NOT NULL CHECK (length(kind) BETWEEN 1 AND 60),
    severity         text NOT NULL CHECK (severity IN ('info', 'warning', 'critical')),
    service          text NOT NULL DEFAULT '',
    summary          text NOT NULL CHECK (length(summary) <= 1000),
    -- A recovery (or a failure to recover) the console tells people about.
    recovery         boolean NOT NULL DEFAULT false,
    imported_at      timestamptz NOT NULL DEFAULT now(),
    acknowledged_at  timestamptz,
    acknowledged_by  text NOT NULL DEFAULT ''
);
CREATE INDEX host_watchdog_events_recent_idx ON host_watchdog_events (occurred_at DESC);
CREATE INDEX host_watchdog_events_open_idx ON host_watchdog_events (occurred_at DESC) WHERE recovery AND acknowledged_at IS NULL;

ALTER TABLE host_watchdog_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE host_watchdog_settings FORCE ROW LEVEL SECURITY;
CREATE POLICY host_watchdog_settings_system ON host_watchdog_settings TO easyrmm_app
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
CREATE POLICY host_watchdog_settings_owner ON host_watchdog_settings TO easyrmm_owner USING (true) WITH CHECK (true);

ALTER TABLE host_watchdog_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE host_watchdog_events FORCE ROW LEVEL SECURITY;
CREATE POLICY host_watchdog_events_system ON host_watchdog_events TO easyrmm_app
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
CREATE POLICY host_watchdog_events_owner ON host_watchdog_events TO easyrmm_owner USING (true) WITH CHECK (true);

GRANT SELECT, UPDATE ON host_watchdog_settings TO easyrmm_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON host_watchdog_events TO easyrmm_app;
GRANT USAGE ON SEQUENCE host_watchdog_events_id_seq TO easyrmm_app;

-- +goose Down

DROP TABLE host_watchdog_events;
DROP TABLE host_watchdog_settings;

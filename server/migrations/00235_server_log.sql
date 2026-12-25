-- The server's own log lines, for the console (ADR-0124). The log spans every
-- organization, so only the system scope reaches it; the route checks for a
-- super administrator. Rows are removed after 14 days, and the table may be
-- left out of backups: nothing depends on it.

-- +goose Up
CREATE TABLE server_log (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    at          timestamptz NOT NULL,
    level       integer NOT NULL,
    message     text NOT NULL,
    attrs       jsonb NOT NULL DEFAULT '{}',
    -- Pulled out of the attributes for filtering.
    request_id  text NOT NULL DEFAULT '',
    method      text NOT NULL DEFAULT '',
    path        text NOT NULL DEFAULT '',
    status      integer,
    duration_ms bigint
);
CREATE INDEX server_log_at ON server_log (at);
CREATE INDEX server_log_request ON server_log (request_id, id) WHERE request_id <> '';
-- Nearly every line is a web request that worked; the others are what is read.
CREATE INDEX server_log_notable ON server_log (id) WHERE (message <> 'http request' OR status IS NULL OR status >= 400);
CREATE INDEX server_log_problems ON server_log (id) WHERE level >= 4;

ALTER TABLE server_log ENABLE ROW LEVEL SECURITY;
ALTER TABLE server_log FORCE ROW LEVEL SECURITY;
CREATE POLICY server_log_all ON server_log FOR ALL USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, DELETE ON server_log TO easyrmm_app;

-- +goose Down
DROP TABLE IF EXISTS server_log;

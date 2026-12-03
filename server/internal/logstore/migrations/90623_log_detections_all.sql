-- The detections of ADR-0060 (slice 8), in the table that held the log clears.
--
-- log_detections now holds a row for each match of any detection
-- (logdetections), made as the events arrive. A detection that opens an alert
-- for each match (a log cleared) has a row for each event; the others have a
-- row for each device, detection, source, code and minute, with how many
-- events it stands for, so that a storm of failed sign-ins is a few rows a
-- minute and not one for each event. occurred_at is the time of the first
-- event of the row. explained says why EasyRMM itself caused the match (a
-- change it made); an explained match opens no alert and the logs show its
-- cause.
--
-- log_own_changes are the changes the agent says its Configure logging made,
-- with their times, so that the audit policy changes they cause (4719,
-- CONFIG_CHANGE) are told from someone else's.

-- +goose Up
ALTER TABLE log_detections
    DROP CONSTRAINT log_detections_kind_check,
    ADD CONSTRAINT log_detections_kind_check CHECK (kind ~ '^[a-z][a-z_]{2,39}$'),
    ADD COLUMN count integer NOT NULL DEFAULT 1 CHECK (count > 0),
    ADD COLUMN explained text NOT NULL DEFAULT '' CHECK (length(explained) <= 200);
CREATE INDEX log_detections_window_idx ON log_detections (device_id, kind, occurred_at);

CREATE TABLE log_own_changes (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    device_id       uuid NOT NULL,
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    kind            text NOT NULL CHECK (kind IN ('audit_policy', 'audit_rules')),
    occurred_at     timestamptz NOT NULL,
    detail          text NOT NULL DEFAULT '' CHECK (length(detail) <= 300),
    received_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX log_own_changes_device_idx ON log_own_changes (device_id, occurred_at);

ALTER TABLE log_own_changes ENABLE ROW LEVEL SECURITY;
ALTER TABLE log_own_changes FORCE ROW LEVEL SECURITY;
CREATE POLICY log_own_changes_tenant ON log_own_changes TO easyrmm_logs_app
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')) OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))
    WITH CHECK (easyrmm_scope_all());
CREATE POLICY log_own_changes_owner ON log_own_changes TO easyrmm_logs_owner USING (true) WITH CHECK (true);
GRANT SELECT, INSERT ON log_own_changes TO easyrmm_logs_app;

-- A search of the whole fleet reads the newest blocks of many devices.
CREATE INDEX log_blocks_org_end_idx ON log_blocks (organization_id, end_time DESC);

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION easyrmm_logs_purge_detections() RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    n bigint;
    m bigint;
    k bigint;
BEGIN
    DELETE FROM log_detections WHERE handled_at IS NOT NULL AND handled_at < now() - interval '30 days';
    GET DIAGNOSTICS n = ROW_COUNT;
    DELETE FROM log_daily_ids WHERE day < (now() - interval '366 days')::date;
    GET DIAGNOSTICS m = ROW_COUNT;
    DELETE FROM log_own_changes WHERE occurred_at < now() - interval '30 days';
    GET DIAGNOSTICS k = ROW_COUNT;
    RETURN n + m + k;
END
$$;
-- +goose StatementEnd

-- +goose Down
-- The log store is never migrated down: dropping it is deleting the logs.
SELECT 1;

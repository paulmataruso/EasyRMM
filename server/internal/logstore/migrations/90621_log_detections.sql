-- Log clears seen in collected events, and the daily count of each event ID
-- (ADR-0060, Detections and trends; ADR-0068).
--
-- log_detections: one row for each log-cleared event (Security 1102, System
-- 104) that ingest saw. It holds who cleared the log, from the event, and
-- nothing else of it. The evaluator in the main database reads the rows not
-- yet handled, opens the alert there, and marks them handled; a row is kept
-- 30 days after that.
--
-- log_daily_ids: how many events of each ID a device logged each day, by
-- source, for trends beyond what the computer's own logs still hold. Counted
-- over every event, not the top few of a block's facts.

-- +goose Up
CREATE TABLE log_detections (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    device_id       uuid NOT NULL,
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    kind            text NOT NULL CHECK (kind IN ('log_cleared')),
    source          text NOT NULL,
    event_id        text NOT NULL,
    log_name        text NOT NULL DEFAULT '',
    actor           text NOT NULL DEFAULT '',
    occurred_at     timestamptz NOT NULL,
    received_at     timestamptz NOT NULL DEFAULT now(),
    handled_at      timestamptz
);
CREATE INDEX log_detections_pending_idx ON log_detections (id) WHERE handled_at IS NULL;

CREATE TABLE log_daily_ids (
    device_id       uuid NOT NULL,
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    day             date NOT NULL,
    source          text NOT NULL,
    event_id        text NOT NULL,
    events          bigint NOT NULL,
    PRIMARY KEY (device_id, day, source, event_id)
);
CREATE INDEX log_daily_ids_org_day_idx ON log_daily_ids (organization_id, day);

ALTER TABLE log_detections ENABLE ROW LEVEL SECURITY;
ALTER TABLE log_detections FORCE ROW LEVEL SECURITY;
ALTER TABLE log_daily_ids ENABLE ROW LEVEL SECURITY;
ALTER TABLE log_daily_ids FORCE ROW LEVEL SECURITY;

CREATE POLICY log_detections_tenant ON log_detections TO easyrmm_logs_app
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')) OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))
    WITH CHECK (easyrmm_scope_all());
CREATE POLICY log_daily_ids_tenant ON log_daily_ids TO easyrmm_logs_app
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')) OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))
    WITH CHECK (easyrmm_scope_all());
CREATE POLICY log_detections_owner ON log_detections TO easyrmm_logs_owner USING (true) WITH CHECK (true);
CREATE POLICY log_daily_ids_owner ON log_daily_ids TO easyrmm_logs_owner USING (true) WITH CHECK (true);

GRANT SELECT, INSERT, UPDATE ON log_detections TO easyrmm_logs_app;
GRANT SELECT, INSERT, UPDATE ON log_daily_ids TO easyrmm_logs_app;

-- Retention for both, called with the store's purge. The runtime role cannot
-- delete rows itself.
-- +goose StatementBegin
CREATE FUNCTION easyrmm_logs_purge_detections() RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    n bigint;
    m bigint;
BEGIN
    DELETE FROM log_detections WHERE handled_at IS NOT NULL AND handled_at < now() - interval '30 days';
    GET DIAGNOSTICS n = ROW_COUNT;
    DELETE FROM log_daily_ids WHERE day < (now() - interval '366 days')::date;
    GET DIAGNOSTICS m = ROW_COUNT;
    RETURN n + m;
END
$$;
-- +goose StatementEnd
REVOKE EXECUTE ON FUNCTION easyrmm_logs_purge_detections() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION easyrmm_logs_purge_detections() TO easyrmm_logs_app;

-- +goose Down
-- The log store is never migrated down: dropping it is deleting the logs.
SELECT 1;

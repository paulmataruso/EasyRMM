-- Retention classes per organization, the forward class, the order blocks were
-- stored in, and the purge of a device's logs (ADR-0060, "The log store" and
-- "Forwarding").
--
-- The store keeps its three first classes (security, operational and debug,
-- chosen by the agent by source) for what it already holds. Blocks stored from
-- now on go into the class of their organization's retention (7, 14, 30, 60,
-- 90, 180 or 365 days; 30 by default) or, for an organization that forwards
-- only, into 'forward', which searches and the console never read and which
-- is kept at most seven days.

-- +goose Up

-- The transaction that stored a block, with its id, gives the order a
-- forwarder walks blocks in: below the horizon (the oldest transaction still
-- running) no block can appear later behind a position. Rows stored before
-- this have 0 and are never forwarded.
ALTER TABLE log_blocks ADD COLUMN tx_id bigint NOT NULL DEFAULT 0;
ALTER TABLE log_blocks ALTER COLUMN tx_id SET DEFAULT (pg_current_xact_id()::text::bigint);
CREATE INDEX log_blocks_tx_idx ON log_blocks (tx_id, id);

ALTER TABLE log_blocks DROP CONSTRAINT log_blocks_retention_class_check;
ALTER TABLE log_blocks ADD CONSTRAINT log_blocks_retention_class_check CHECK (retention_class IN
    ('security', 'operational', 'debug', 'd7', 'd14', 'd30', 'd60', 'd90', 'd180', 'd365', 'forward'));

CREATE TABLE log_blocks_d7      PARTITION OF log_blocks FOR VALUES IN ('d7')      PARTITION BY RANGE (start_time);
CREATE TABLE log_blocks_d14     PARTITION OF log_blocks FOR VALUES IN ('d14')     PARTITION BY RANGE (start_time);
CREATE TABLE log_blocks_d30     PARTITION OF log_blocks FOR VALUES IN ('d30')     PARTITION BY RANGE (start_time);
CREATE TABLE log_blocks_d60     PARTITION OF log_blocks FOR VALUES IN ('d60')     PARTITION BY RANGE (start_time);
CREATE TABLE log_blocks_d90     PARTITION OF log_blocks FOR VALUES IN ('d90')     PARTITION BY RANGE (start_time);
CREATE TABLE log_blocks_d180    PARTITION OF log_blocks FOR VALUES IN ('d180')    PARTITION BY RANGE (start_time);
CREATE TABLE log_blocks_d365    PARTITION OF log_blocks FOR VALUES IN ('d365')    PARTITION BY RANGE (start_time);
CREATE TABLE log_blocks_forward PARTITION OF log_blocks FOR VALUES IN ('forward') PARTITION BY RANGE (start_time);
CREATE TABLE log_blocks_d7_default      PARTITION OF log_blocks_d7      DEFAULT;
CREATE TABLE log_blocks_d14_default     PARTITION OF log_blocks_d14     DEFAULT;
CREATE TABLE log_blocks_d30_default     PARTITION OF log_blocks_d30     DEFAULT;
CREATE TABLE log_blocks_d60_default     PARTITION OF log_blocks_d60     DEFAULT;
CREATE TABLE log_blocks_d90_default     PARTITION OF log_blocks_d90     DEFAULT;
CREATE TABLE log_blocks_d180_default    PARTITION OF log_blocks_d180    DEFAULT;
CREATE TABLE log_blocks_d365_default    PARTITION OF log_blocks_d365    DEFAULT;
CREATE TABLE log_blocks_forward_default PARTITION OF log_blocks_forward DEFAULT;

-- Partitions a month ahead, for every class.
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION easyrmm_logs_ensure_partitions(months_ahead integer) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    cls text;
    m date;
    made integer := 0;
    part text;
BEGIN
    IF months_ahead < 0 OR months_ahead > 24 THEN
        RAISE EXCEPTION 'months_ahead out of range';
    END IF;
    FOREACH cls IN ARRAY ARRAY['security', 'operational', 'debug', 'd7', 'd14', 'd30', 'd60', 'd90', 'd180', 'd365', 'forward'] LOOP
        FOR i IN -1..months_ahead LOOP
            m := (date_trunc('month', now() AT TIME ZONE 'UTC') + make_interval(months => i))::date;
            part := format('log_blocks_%s_%s', cls, to_char(m, 'YYYYMM'));
            IF to_regclass(part) IS NULL THEN
                EXECUTE format('CREATE TABLE %I PARTITION OF %I FOR VALUES FROM (%L) TO (%L)',
                    part, 'log_blocks_' || cls, (m::timestamp AT TIME ZONE 'UTC'), ((m + interval '1 month')::timestamp AT TIME ZONE 'UTC'));
                made := made + 1;
            END IF;
        END LOOP;
    END LOOP;
    RETURN made;
END
$$;
-- +goose StatementEnd

-- Retention for every class: whole monthly partitions past it are dropped, the
-- rest is deleted by time. The forward class is kept at most seven days.
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION easyrmm_logs_purge(OUT partitions_dropped integer, OUT blocks_deleted bigint) RETURNS record
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    cls text;
    keep interval;
    r record;
    n bigint;
BEGIN
    partitions_dropped := 0;
    blocks_deleted := 0;
    FOR cls, keep IN VALUES ('security', interval '365 days'), ('operational', interval '90 days'), ('debug', interval '7 days'),
        ('d7', interval '7 days'), ('d14', interval '14 days'), ('d30', interval '30 days'), ('d60', interval '60 days'),
        ('d90', interval '90 days'), ('d180', interval '180 days'), ('d365', interval '365 days'), ('forward', interval '7 days') LOOP
        FOR r IN
            SELECT c.relname,
                   (regexp_match(pg_get_expr(c.relpartbound, c.oid), 'TO \(''([^'']+)''\)'))[1]::timestamptz AS upper_bound
              FROM pg_inherits i
              JOIN pg_class c ON c.oid = i.inhrelid
              JOIN pg_class p ON p.oid = i.inhparent
             WHERE p.relname = 'log_blocks_' || cls
               AND pg_get_expr(c.relpartbound, c.oid) <> 'DEFAULT'
        LOOP
            IF r.upper_bound IS NOT NULL AND r.upper_bound < now() - keep - interval '2 days' THEN
                EXECUTE format('DROP TABLE %I', r.relname);
                partitions_dropped := partitions_dropped + 1;
            END IF;
        END LOOP;
        EXECUTE format('DELETE FROM %I WHERE end_time < now() - %L::interval', 'log_blocks_' || cls, keep);
        GET DIAGNOSTICS n = ROW_COUNT;
        blocks_deleted := blocks_deleted + n;
    END LOOP;
    DELETE FROM log_hourly_facts WHERE hour < now() - interval '366 days';
    RETURN;
END
$$;
-- +goose StatementEnd

SELECT easyrmm_logs_ensure_partitions(2);

-- Purging a device's logs (an organization administrator's request, a removed
-- device's, or one moved to another organization): the runtime role cannot
-- delete, so a function does, and returns what it deleted.
-- +goose StatementBegin
CREATE FUNCTION easyrmm_logs_purge_device(p_device uuid, OUT blocks_deleted bigint, OUT events_deleted bigint) RETURNS record
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    SELECT count(*), coalesce(sum(event_count), 0) INTO blocks_deleted, events_deleted FROM log_blocks WHERE device_id = p_device;
    DELETE FROM log_blocks WHERE device_id = p_device;
    DELETE FROM log_hourly_facts WHERE device_id = p_device;
END
$$;
-- +goose StatementEnd
REVOKE EXECUTE ON FUNCTION easyrmm_logs_purge_device(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION easyrmm_logs_purge_device(uuid) TO easyrmm_logs_app;

-- +goose Down
-- The log store is never migrated down: dropping it is deleting the logs.
SELECT 1;

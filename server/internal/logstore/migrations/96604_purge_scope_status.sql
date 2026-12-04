-- A purge of an organization or a site also removes the logging status its
-- devices reported (log_device_status, migration 96603). The function keeps its
-- name and parameters, so a server rolled back to the release before still calls
-- it; it only deletes one more table.

-- +goose Up
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION easyrmm_logs_purge_scope(p_kind text, p_id uuid, OUT blocks_deleted bigint, OUT events_deleted bigint) RETURNS record
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    IF p_kind NOT IN ('organization', 'site') THEN
        RAISE EXCEPTION 'a purge is of an organization or a site';
    END IF;
    IF p_kind = 'organization' THEN
        SELECT count(*), coalesce(sum(event_count), 0) INTO blocks_deleted, events_deleted FROM log_blocks WHERE organization_id = p_id;
        DELETE FROM log_blocks WHERE organization_id = p_id;
        DELETE FROM log_hourly_facts WHERE organization_id = p_id;
        DELETE FROM log_detections WHERE organization_id = p_id;
        DELETE FROM log_daily_ids WHERE organization_id = p_id;
        DELETE FROM log_own_changes WHERE organization_id = p_id;
        DELETE FROM log_device_status WHERE organization_id = p_id;
    ELSE
        SELECT count(*), coalesce(sum(event_count), 0) INTO blocks_deleted, events_deleted FROM log_blocks WHERE site_id = p_id;
        DELETE FROM log_blocks WHERE site_id = p_id;
        DELETE FROM log_hourly_facts WHERE site_id = p_id;
        DELETE FROM log_detections WHERE site_id = p_id;
        DELETE FROM log_daily_ids WHERE site_id = p_id;
        DELETE FROM log_own_changes WHERE site_id = p_id;
        DELETE FROM log_device_status WHERE site_id = p_id;
    END IF;
END
$$;
-- +goose StatementEnd

-- +goose Down
-- The log store is never migrated down: dropping it is deleting the logs.
SELECT 1;

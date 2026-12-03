-- Purging the logs of a whole organization or site (ADR-0060, "Removed devices'
-- logs stay until retention ends"): when the main database deletes one, or a
-- super administrator purges logs of an organization the main database no
-- longer has. The runtime role cannot delete, so a function does, and returns
-- what it deleted. Added beside easyrmm_logs_purge_device, which is not changed.

-- +goose Up
-- +goose StatementBegin
CREATE FUNCTION easyrmm_logs_purge_scope(p_kind text, p_id uuid, OUT blocks_deleted bigint, OUT events_deleted bigint) RETURNS record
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
    ELSE
        SELECT count(*), coalesce(sum(event_count), 0) INTO blocks_deleted, events_deleted FROM log_blocks WHERE site_id = p_id;
        DELETE FROM log_blocks WHERE site_id = p_id;
        DELETE FROM log_hourly_facts WHERE site_id = p_id;
        DELETE FROM log_detections WHERE site_id = p_id;
        DELETE FROM log_daily_ids WHERE site_id = p_id;
        DELETE FROM log_own_changes WHERE site_id = p_id;
    END IF;
END
$$;
-- +goose StatementEnd
REVOKE EXECUTE ON FUNCTION easyrmm_logs_purge_scope(text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION easyrmm_logs_purge_scope(text, uuid) TO easyrmm_logs_app;

-- +goose Down
-- The log store is never migrated down: dropping it is deleting the logs.
SELECT 1;

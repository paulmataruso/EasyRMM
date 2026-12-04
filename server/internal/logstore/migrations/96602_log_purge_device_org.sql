-- Purging a device's logs of one organization (ADR-0060, "A device moved to
-- another organization"): its earlier logs stay with the organization that held
-- it then, and the move dialog offers to delete them after seven days. The
-- device's logs of the organization it is in now are not touched. The runtime
-- role cannot delete, so a function does, and returns what it deleted. Added
-- beside easyrmm_logs_purge_device, which is not changed.

-- +goose Up
-- +goose StatementBegin
CREATE FUNCTION easyrmm_logs_purge_device_org(p_device uuid, p_org uuid, OUT blocks_deleted bigint, OUT events_deleted bigint) RETURNS record
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
    SELECT count(*), coalesce(sum(event_count), 0) INTO blocks_deleted, events_deleted
        FROM log_blocks WHERE device_id = p_device AND organization_id = p_org;
    DELETE FROM log_blocks WHERE device_id = p_device AND organization_id = p_org;
    DELETE FROM log_hourly_facts WHERE device_id = p_device AND organization_id = p_org;
    DELETE FROM log_detections WHERE device_id = p_device AND organization_id = p_org;
END
$$;
-- +goose StatementEnd
REVOKE EXECUTE ON FUNCTION easyrmm_logs_purge_device_org(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION easyrmm_logs_purge_device_org(uuid, uuid) TO easyrmm_logs_app;

-- +goose Down
-- The log store is never migrated down: dropping it is deleting the logs.
SELECT 1;

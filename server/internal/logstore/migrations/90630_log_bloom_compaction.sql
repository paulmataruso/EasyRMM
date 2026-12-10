-- Block compaction and bloom filters (ADR-0060 amendment, logging platform).
--
-- Agents upload every ten seconds, so a block holds about twenty events. An
-- hourly job merges a device's small blocks of one source and hour into blocks
-- of a few hundred events, which compress better and leave twenty times fewer
-- rows to read. Each block carries a bloom filter of the three-byte windows of
-- its text (internal/logblock/bloom.go): a text search skips a block whose
-- filter lacks a window of the needle, without opening it.

-- +goose Up
ALTER TABLE log_blocks ADD COLUMN bloom bytea;

-- The compaction job finds small blocks by their end time.
CREATE INDEX log_blocks_small_idx ON log_blocks (end_time) WHERE event_count < 400;

-- Whether a block with this filter may hold a needle: every window's three
-- bits are set. a and b are the numbers logblock.Probe makes; position i of a
-- window is (a + i*b) mod bits, as in BuildBloom. A block without a filter
-- (stored before this migration) may hold anything.
-- +goose StatementBegin
CREATE FUNCTION easyrmm_bloom_has(bloom bytea, a bigint[], b bigint[]) RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $$
    SELECT bloom IS NULL OR NOT EXISTS (
        SELECT 1 FROM unnest(a, b) AS w(wa, wb), generate_series(0, 2) AS i
        WHERE get_bit(bloom, ((wa + i * wb) % (8 * length(bloom)))::integer) = 0)
$$;
-- +goose StatementEnd

-- The runtime role cannot delete blocks. Compaction replaces a device's blocks
-- by their merge, so this deletes exactly the named ones of one device, and
-- says how many it deleted; the caller inserts the merge in the same
-- transaction and rolls back if the number is not the one it named. The
-- forward class is never compacted.
-- +goose StatementBegin
CREATE FUNCTION easyrmm_logs_delete_blocks(p_device uuid, p_ids bigint[]) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
    n bigint;
BEGIN
    DELETE FROM log_blocks WHERE device_id = p_device AND id = ANY (p_ids) AND retention_class <> 'forward';
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END;
$$;
-- +goose StatementEnd

REVOKE EXECUTE ON FUNCTION easyrmm_logs_delete_blocks(uuid, bigint[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION easyrmm_logs_delete_blocks(uuid, bigint[]) TO easyrmm_logs_app;

-- +goose Down
-- The log store is never migrated down: dropping it is deleting the logs.
SELECT 1;

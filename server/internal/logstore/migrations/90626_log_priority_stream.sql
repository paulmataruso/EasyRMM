-- Two streams per device (ADR-0060, Batches): the priority sources' blocks and
-- the others' each have a position of their own, so that a slow link delivers
-- the priority blocks first without the position of one passing blocks of the
-- other. acked_seq stays the position of the other stream (and of a device that
-- sends one stream); priority_acked_seq is the priority stream's. A device that
-- has sent one stream so far has both at the same number.

-- +goose Up
ALTER TABLE log_streams ADD COLUMN priority_acked_seq bigint NOT NULL DEFAULT 0;
UPDATE log_streams SET priority_acked_seq = acked_seq;

-- +goose Down
-- The log store is never migrated down: dropping it is deleting the logs.
SELECT 1;

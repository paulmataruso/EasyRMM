-- ADR-0061, step 1's gate: whether a device's EasyRMM agent announced it can
-- parse a move instruction (move.easyrmm). The heartbeat writes it when it
-- changes; false until an agent has checked in after this migration.

-- +goose Up
ALTER TABLE devices ADD COLUMN agent_move_capable boolean NOT NULL DEFAULT false;

-- +goose Down
ALTER TABLE devices DROP COLUMN agent_move_capable;

-- ADR-0061: the address an agent last reached the server on, so that
-- operators can follow a move device by device. Written by the heartbeat
-- only when it changes; empty until an agent has checked in after this
-- migration.

-- +goose Up
ALTER TABLE devices ADD COLUMN agent_last_origin text CHECK (agent_last_origin IS NULL OR length(agent_last_origin) <= 300);

-- +goose Down
ALTER TABLE devices DROP COLUMN agent_last_origin;

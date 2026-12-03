-- ADR-0061, step 5: the MeshCentral host the MeshAgent on a device says its
-- settings name (host and port), as the EasyRMM agent reports it. Written by
-- the heartbeat when it changes; empty until a heartbeat after this migration
-- carries it.

-- +goose Up
ALTER TABLE devices ADD COLUMN agent_mesh_host text CHECK (agent_mesh_host IS NULL OR length(agent_mesh_host) <= 300);

-- +goose Down
ALTER TABLE devices DROP COLUMN agent_mesh_host;

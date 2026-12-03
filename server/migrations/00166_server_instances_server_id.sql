-- ADR-0061 slice 4: which server (the ID in its data directory, serverenv)
-- each running process belongs to, so that two live processes that name one
-- ID, a cloned data directory, can be seen. NULL until the process has
-- written it (the first minute of its life, or a build before this one).

-- +goose Up
ALTER TABLE server_instances ADD COLUMN server_id text CHECK (server_id IS NULL OR length(server_id) BETWEEN 16 AND 64);

-- +goose Down
ALTER TABLE server_instances DROP COLUMN server_id;

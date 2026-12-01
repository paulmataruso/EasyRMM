-- ADR-0071: a removed Windows device whose MeshAgent may remain is listed in
-- the console until it is settled. Until now only the agent's own
-- confirmation settled it, so a computer that never came back kept the
-- banner for the whole retention period. mesh_settled_at says that someone
-- asserted the remote access is gone or accepted it as it is (who, in
-- mesh_settled_by and mesh_settled_label, and how in mesh_settled_how), or
-- that the server found a device enrolled again with the same MeshAgent node.
-- The row is changed only with the system scope, as before.

-- +goose Up
ALTER TABLE retired_devices
    ADD COLUMN mesh_settled_at    timestamptz,
    ADD COLUMN mesh_settled_how   text CHECK (mesh_settled_how IN ('removed', 'dismissed', 'enrolled_again')),
    ADD COLUMN mesh_settled_by    uuid,
    ADD COLUMN mesh_settled_label text NOT NULL DEFAULT '' CHECK (length(mesh_settled_label) <= 320),
    ADD CONSTRAINT retired_devices_settled_together CHECK ((mesh_settled_at IS NULL) = (mesh_settled_how IS NULL));

-- +goose Down
ALTER TABLE retired_devices
    DROP CONSTRAINT retired_devices_settled_together,
    DROP COLUMN mesh_settled_label, DROP COLUMN mesh_settled_by, DROP COLUMN mesh_settled_how, DROP COLUMN mesh_settled_at;

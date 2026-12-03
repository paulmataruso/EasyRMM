-- ADR-0061 slice 5: step 2 of a move, remote access. MeshCentral moves to the
-- move's new MeshCentral name when a super administrator takes the step; the
-- row records when and by whom. A move back reverses it with the move.

-- +goose Up
ALTER TABLE name_moves
    ADD COLUMN remote_moved_at timestamptz,
    ADD COLUMN remote_moved_by uuid REFERENCES users (id) ON DELETE SET NULL,
    ADD CONSTRAINT name_moves_remote_has_mesh CHECK (remote_moved_at IS NULL OR to_mesh IS NOT NULL);

-- +goose Down
ALTER TABLE name_moves
    DROP CONSTRAINT name_moves_remote_has_mesh,
    DROP COLUMN remote_moved_by,
    DROP COLUMN remote_moved_at;

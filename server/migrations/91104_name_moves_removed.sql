-- ADR-0061 slice 8: step 5, removing the old name. When it is taken the old
-- pair is no longer served and the move is finished: Move back is gone.

-- +goose Up
ALTER TABLE name_moves
    ADD COLUMN removed_at timestamptz,
    ADD COLUMN removed_by uuid REFERENCES users (id) ON DELETE SET NULL,
    -- True when a super administrator took the step over a list of waits
    -- ("Remove anyway").
    ADD COLUMN removed_anyway boolean NOT NULL DEFAULT false,
    ADD CONSTRAINT name_moves_removed_after_redirect CHECK (removed_at IS NULL OR moved_back_at IS NULL);

-- +goose Down
ALTER TABLE name_moves
    DROP CONSTRAINT name_moves_removed_after_redirect,
    DROP COLUMN removed_anyway,
    DROP COLUMN removed_by,
    DROP COLUMN removed_at;

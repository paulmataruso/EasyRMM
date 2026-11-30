-- ADR-0061 slice 4: moving the deployment to a new name.
--
--   name_moves  one row per move of agents from one name pair to another: the
--               pairs, who started it and how, when, and whether it was moved
--               back. Like settings, a platform table: the deployment's, not
--               an organization's, so no row-level security, and written only
--               by the server. generation grows with every start or move back
--               and never goes backwards, even across a restore: each value is
--               the larger of the time in milliseconds and the last plus one
--               (ADR-0052's rollback guards read it).
--
-- The primary pair is the target of the last move not moved back; with no move
-- it is the pair .env names. Nothing here changes by itself.

-- +goose Up
CREATE TABLE name_moves (
    id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    generation    bigint NOT NULL UNIQUE CHECK (generation > 0),
    from_console  text NOT NULL CHECK (length(from_console) BETWEEN 1 AND 300),
    from_mesh     text CHECK (from_mesh IS NULL OR length(from_mesh) BETWEEN 1 AND 300),
    to_console    text NOT NULL CHECK (length(to_console) BETWEEN 1 AND 300),
    to_mesh       text CHECK (to_mesh IS NULL OR length(to_mesh) BETWEEN 1 AND 300),
    started_by    uuid REFERENCES users (id) ON DELETE SET NULL,
    started_via   text NOT NULL CHECK (started_via IN ('console', 'host')),
    started_at    timestamptz NOT NULL DEFAULT now(),
    moved_back_at timestamptz,
    moved_back_by uuid REFERENCES users (id) ON DELETE SET NULL,
    -- The move's start is the order agents apply instructions in.
    CHECK (from_console <> to_console)
);
CREATE INDEX name_moves_open_idx ON name_moves (generation DESC) WHERE moved_back_at IS NULL;

GRANT SELECT, INSERT, UPDATE ON name_moves TO easyrmm_app;

-- +goose Down
DROP TABLE name_moves;

-- Quick Assist: the time of each step of a session's start, so the wait from
-- the user's Allow to a usable remote session can be measured (ADR-0080).

-- +goose Up
ALTER TABLE quick_assist_sessions ADD COLUMN step_times jsonb NOT NULL DEFAULT '{}'::jsonb;

-- +goose Down
ALTER TABLE quick_assist_sessions DROP COLUMN IF EXISTS step_times;

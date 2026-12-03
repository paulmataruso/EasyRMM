-- Quick Assist remote engines (ADR-0095): which engine a session uses, and why
-- it is not the one that was chosen when the runner fell back.

-- +goose Up
ALTER TABLE quick_assist_sessions
    ADD COLUMN engine text NOT NULL DEFAULT 'meshagent' CHECK (engine IN ('meshagent', 'direct')),
    ADD COLUMN engine_note text NOT NULL DEFAULT '' CHECK (char_length(engine_note) <= 300);

-- +goose Down
ALTER TABLE quick_assist_sessions DROP COLUMN IF EXISTS engine_note, DROP COLUMN IF EXISTS engine;

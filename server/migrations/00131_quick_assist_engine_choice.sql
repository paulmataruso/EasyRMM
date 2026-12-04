-- Which Quick Assist engine to use (ADR-0095): a link may name one, an
-- organization may name one, and the platform has a default for each system.
-- An empty choice inherits the next wider one.

-- +goose Up
ALTER TABLE quick_assist_links ADD COLUMN engine text CHECK (engine IN ('meshagent', 'direct'));
ALTER TABLE quick_assist_orgs ADD COLUMN engine text CHECK (engine IN ('meshagent', 'direct'));

-- +goose Down
ALTER TABLE quick_assist_orgs DROP COLUMN IF EXISTS engine;
ALTER TABLE quick_assist_links DROP COLUMN IF EXISTS engine;

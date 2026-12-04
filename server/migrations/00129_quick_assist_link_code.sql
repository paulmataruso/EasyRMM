-- Quick Assist: the 9-character link code (ADR-0080). The code is made from the
-- link's token, so only its hash is kept; links made before this have no code.

-- +goose Up
ALTER TABLE quick_assist_links ADD COLUMN code_hash bytea;
CREATE UNIQUE INDEX quick_assist_links_code_hash ON quick_assist_links (code_hash) WHERE code_hash IS NOT NULL;

-- +goose Down
DROP INDEX IF EXISTS quick_assist_links_code_hash;
ALTER TABLE quick_assist_links DROP COLUMN IF EXISTS code_hash;

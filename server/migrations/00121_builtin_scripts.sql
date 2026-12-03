-- The built-in script library (ADR-0094). The scripts that ship with
-- EasyRMM are rows of the scripts table, written by the server when it
-- starts, so that everything that takes a script takes them too.
--
-- * builtin_key is a built-in script's permanent key ("win.disk.space-check");
--   NULL for an installation's own scripts. A built-in script is at the
--   shared level. Only the server's start writes the column: nothing in the
--   API reads it in or changes it.
-- * category is the section a script is listed under, '' for none: one of
--   the library's fixed list for a built-in script, and optional on an
--   installation's own (the service checks the name against the list).
-- * A name is unique at its level among an installation's own scripts only.
--   Two built-in scripts share a name when one is for Windows and one for
--   Linux, and a built-in script's name must never collide with a name an
--   installation already uses.
-- * A category is part of what a script is: changing it is an edit.
--
-- No new table, so no new row-level security or grant: built-in scripts are
-- shared rows, which every scope reads and only the whole-platform scope
-- writes.

-- +goose Up
ALTER TABLE scripts
    ADD COLUMN builtin_key text CHECK (length(builtin_key) BETWEEN 1 AND 120),
    ADD COLUMN category text NOT NULL DEFAULT '' CHECK (length(category) <= 60),
    ADD CONSTRAINT scripts_builtin_shared CHECK (builtin_key IS NULL OR (organization_id IS NULL AND site_id IS NULL));
CREATE UNIQUE INDEX scripts_builtin_key ON scripts (builtin_key) WHERE builtin_key IS NOT NULL;
DROP INDEX scripts_name_key;
CREATE UNIQUE INDEX scripts_name_key ON scripts (organization_id, site_id, lower(name)) NULLS NOT DISTINCT
    WHERE builtin_key IS NULL;
DROP TRIGGER scripts_touch ON scripts;
CREATE TRIGGER scripts_touch BEFORE UPDATE OF name, description, shell, pwsh_fallback, body, timeout_seconds, category ON scripts
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

-- +goose Down
-- Built-in scripts cannot be kept without their key: nothing would tell them
-- from an installation's own, and their names may repeat. The server writes
-- them again when it starts with this migration applied. Jobs that ran them
-- keep their own copy. Row level security binds the owner too: these rows
-- are everyone's.
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM scripts WHERE builtin_key IS NOT NULL;
DROP TRIGGER scripts_touch ON scripts;
DROP INDEX scripts_name_key;
DROP INDEX scripts_builtin_key;
ALTER TABLE scripts
    DROP CONSTRAINT scripts_builtin_shared,
    DROP COLUMN category,
    DROP COLUMN builtin_key;
CREATE UNIQUE INDEX scripts_name_key ON scripts (organization_id, site_id, lower(name)) NULLS NOT DISTINCT;
CREATE TRIGGER scripts_touch BEFORE UPDATE OF name, description, shell, pwsh_fallback, body, timeout_seconds ON scripts
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

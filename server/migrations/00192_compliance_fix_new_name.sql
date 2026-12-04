-- The new name a fix gives a built-in account (renaming is always allowed; ADR-0073 amended 2026-12-04). It is kept on the
-- item so that an approval, which dispatches later, renames to the name that was agreed to.

-- +goose Up
ALTER TABLE compliance_fix_items ADD COLUMN new_name text NOT NULL DEFAULT '' CHECK (length(new_name) <= 20);

-- +goose Down
ALTER TABLE compliance_fix_items DROP COLUMN new_name;

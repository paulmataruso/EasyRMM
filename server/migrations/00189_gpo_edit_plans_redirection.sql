-- ADR-0083 amendment 42: Folder Redirection is an area of the typed GPO editors.

-- +goose Up
ALTER TABLE gpo_edit_plans DROP CONSTRAINT IF EXISTS gpo_edit_plans_area_check;
ALTER TABLE gpo_edit_plans ADD CONSTRAINT gpo_edit_plans_area_check
    CHECK (area IN ('security', 'audit', 'scripts', 'firewall', 'preferences', 'redirection'));

-- +goose Down
ALTER TABLE gpo_edit_plans DROP CONSTRAINT IF EXISTS gpo_edit_plans_area_check;
ALTER TABLE gpo_edit_plans ADD CONSTRAINT gpo_edit_plans_area_check
    CHECK (area IN ('security', 'audit', 'scripts', 'firewall', 'preferences'));

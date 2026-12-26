-- Several saved accounts per level (ADR-0126, amending ADR-0108 and ADR-0079). A level may now keep more than one
-- account for a purpose and scope, told apart by label, and one of them is the default: the one a session uses when
-- nobody chooses, and the one the chooser shows first.

-- +goose Up
-- Every row there is today is the only one of its slot, so each becomes its default. The column is added with that
-- value and only then defaults to false, which needs no UPDATE (the table's row security would hide the rows from one).
ALTER TABLE saved_accounts ADD COLUMN is_default boolean NOT NULL DEFAULT true;
ALTER TABLE saved_accounts ALTER COLUMN is_default SET DEFAULT false;

DROP INDEX saved_accounts_user_uq;
DROP INDEX saved_accounts_shared_uq;
-- A slot is a level target, a purpose, a scope and, for a personal account, the person. Shared accounts have no
-- person, and NULLS NOT DISTINCT makes them one slot.
CREATE UNIQUE INDEX saved_accounts_label_uq ON saved_accounts
    (coalesce(group_id, site_id, organization_id), purpose, scope, user_id, lower(label)) NULLS NOT DISTINCT;
CREATE UNIQUE INDEX saved_accounts_default_uq ON saved_accounts
    (coalesce(group_id, site_id, organization_id), purpose, scope, user_id) NULLS NOT DISTINCT WHERE is_default;

-- +goose Down
-- The old indexes allow one account per slot, so only each slot's default (or, without one, its oldest) is kept.
ALTER TABLE saved_accounts NO FORCE ROW LEVEL SECURITY;
DELETE FROM saved_accounts WHERE id NOT IN (
    SELECT DISTINCT ON (coalesce(group_id, site_id, organization_id), purpose, scope, user_id) id FROM saved_accounts
    ORDER BY coalesce(group_id, site_id, organization_id), purpose, scope, user_id, is_default DESC, created_at, id);
ALTER TABLE saved_accounts FORCE ROW LEVEL SECURITY;
DROP INDEX saved_accounts_default_uq;
DROP INDEX saved_accounts_label_uq;
ALTER TABLE saved_accounts DROP COLUMN is_default;
CREATE UNIQUE INDEX saved_accounts_user_uq ON saved_accounts (coalesce(group_id, site_id, organization_id), purpose, user_id) WHERE scope = 'user';
CREATE UNIQUE INDEX saved_accounts_shared_uq ON saved_accounts (coalesce(group_id, site_id, organization_id), purpose) WHERE scope = 'shared';

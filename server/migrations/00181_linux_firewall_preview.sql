-- Removing the extra rules of a Linux firewall template (ADR-0090, amended): the preview the removal is judged
-- against, when it was made, and the time a removal that was not kept puts its rules back.

-- +goose Up
ALTER TABLE linux_firewall_drift
    ADD COLUMN extra_rules     jsonb NOT NULL DEFAULT '[]' CHECK (jsonb_typeof(extra_rules) = 'array'),
    ADD COLUMN previewed_at    timestamptz,
    ADD COLUMN revert_deadline timestamptz;

-- +goose Down
ALTER TABLE linux_firewall_drift
    DROP COLUMN extra_rules,
    DROP COLUMN previewed_at,
    DROP COLUMN revert_deadline;

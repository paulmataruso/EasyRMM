-- The degradation alert kinds' shared policies (ADR-0065, slice 6). Kinds are
-- a shape check since 00057, so no table changes. A disk's errors growing are as
-- serious as a failing disk and on; a battery losing capacity or a disk's wear
-- rising are each MSP's call, as a worn battery and a worn disk are, and off. A
-- name an administrator already uses is tried once more with " (degradation)"
-- appended.

-- +goose Up
SELECT set_config('easyrmm.scope_all', 'on', true);
WITH wanted (name, description, kind, threshold, minutes, severity, enabled) AS (VALUES
    ('Disk errors rising', 'A disk''s reallocated sectors and media errors grew by at least this many in the last 7 days.', 'disk_errors_rising', 5, 30, 'warning', true),
    ('Disk wear rising fast', 'A disk''s used endurance grew by at least this many points in the last 30 days.', 'disk_wear_rising', 5, 30, 'warning', false),
    ('Battery capacity falling', 'A battery''s wear grew by at least this many points in the last 30 days: it holds less charge than it did.', 'battery_falling', 5, 30, 'warning', false)
), first AS (
    INSERT INTO alert_policies (name, description, kind, threshold, minutes, severity, enabled)
    SELECT name, description, kind, threshold, minutes, severity, enabled FROM wanted
    ON CONFLICT DO NOTHING
    RETURNING kind
)
INSERT INTO alert_policies (name, description, kind, threshold, minutes, severity, enabled)
SELECT name || ' (degradation)', description, kind, threshold, minutes, severity, enabled
FROM wanted WHERE kind NOT IN (SELECT kind FROM first)
ON CONFLICT DO NOTHING;

-- +goose Down
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM alerts WHERE kind IN ('battery_falling', 'disk_wear_rising', 'disk_errors_rising');
DELETE FROM alert_policies WHERE kind IN ('battery_falling', 'disk_wear_rising', 'disk_errors_rising');

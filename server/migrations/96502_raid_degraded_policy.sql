-- The RAID alert (ADR-0065, slice 8, amended 2026-12-04): one alert a device
-- while RAID arrays, virtual drives or drives are in a failing state. Kinds are a
-- shape check since 00057, so no table changes. On by default: a degraded array
-- is a disk away from data loss. A name an administrator already uses is tried
-- once more with " (RAID)" appended.

-- +goose Up
SELECT set_config('easyrmm.scope_all', 'on', true);
WITH wanted (name, description, kind, threshold, minutes, severity, enabled) AS (VALUES
    ('RAID degraded', 'A RAID array, virtual drive or drive is failing: the number at or above which to alert.', 'raid_degraded', 1, 5, 'critical', true)
), first AS (
    INSERT INTO alert_policies (name, description, kind, threshold, minutes, severity, enabled)
    SELECT name, description, kind, threshold, minutes, severity, enabled FROM wanted
    ON CONFLICT DO NOTHING
    RETURNING kind
)
INSERT INTO alert_policies (name, description, kind, threshold, minutes, severity, enabled)
SELECT name || ' (RAID)', description, kind, threshold, minutes, severity, enabled
FROM wanted WHERE kind NOT IN (SELECT kind FROM first)
ON CONFLICT DO NOTHING;

-- +goose Down
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM alerts WHERE kind = 'raid_degraded';
DELETE FROM alert_policies WHERE kind = 'raid_degraded';

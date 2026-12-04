-- The server hardware alert (ADR-0098): one alert a device while power supplies,
-- fans or temperatures that the server's management controller reports over
-- Redfish are in a failing state. Kinds are a shape check since 00057, so no
-- table changes. On by default: it can only open for a server whose controller
-- is read, and a failed supply or fan is a failure away from an outage. A name
-- an administrator already uses is tried once more with " (controller)"
-- appended.

-- +goose Up
SELECT set_config('easyrmm.scope_all', 'on', true);
WITH wanted (name, description, kind, threshold, minutes, severity, enabled) AS (VALUES
    ('Server hardware failing', 'A power supply, fan or temperature that the server''s management controller reports is failing: the number at or above which to alert.', 'server_hardware', 1, 5, 'critical', true)
), first AS (
    INSERT INTO alert_policies (name, description, kind, threshold, minutes, severity, enabled)
    SELECT name, description, kind, threshold, minutes, severity, enabled FROM wanted
    ON CONFLICT DO NOTHING
    RETURNING kind
)
INSERT INTO alert_policies (name, description, kind, threshold, minutes, severity, enabled)
SELECT name || ' (controller)', description, kind, threshold, minutes, severity, enabled
FROM wanted WHERE kind NOT IN (SELECT kind FROM first)
ON CONFLICT DO NOTHING;

-- +goose Down
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM alerts WHERE kind = 'server_hardware';
DELETE FROM alert_policies WHERE kind = 'server_hardware';

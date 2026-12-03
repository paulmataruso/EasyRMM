-- Hardware health beyond disks (ADR-0065, slices 2 to 5, and software RAID of
-- slice 8): memory modules, the motherboard, batteries, hardware error
-- counters, temperatures and fans, RAID arrays. One latest row per thing a
-- device's agent reported, judged by the server's rules, plus a row per kind
-- for the kind's own state, so that "unsupported: a virtual machine" and
-- "unavailable: needs a driver" are kept, not turned into an empty list. The
-- battery and hardware_errors alert kinds need no change to the alert tables:
-- kinds are a shape check since 00057, and subject comes from 00031.

-- +goose Up

-- kind is what the row is about. item_key is '' for the kind's own row, else
-- what names the thing within the kind (BAT0, mc0/dimm1, temperature:coretemp/
-- Package id 0). state is healthy, warning, failing, unknown, unsupported or
-- unavailable for judged things and reported for what EasyRMM shows without
-- judging. facts is what the console shows. metric is the number the alert
-- kinds watch: wear in percent for a battery, uncorrected errors for a memory
-- controller and for the WHEA events.
CREATE TABLE device_hardware_items (
    device_id   uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    kind        text NOT NULL CHECK (kind IN ('memory', 'memory_module', 'board', 'battery', 'memory_errors', 'whea', 'sensor', 'raid')),
    item_key    text NOT NULL CHECK (length(item_key) <= 200),
    label       text NOT NULL CHECK (length(label) <= 200),
    state       text NOT NULL CHECK (state IN ('healthy', 'warning', 'failing', 'unknown', 'unsupported', 'unavailable', 'reported')),
    reason      text NOT NULL CHECK (reason ~ '^[a-z_]{0,40}$'),
    detail      text NOT NULL CHECK (length(detail) <= 500),
    facts       jsonb NOT NULL CHECK (jsonb_typeof(facts) = 'object'),
    metric      double precision,
    received_at timestamptz NOT NULL,
    PRIMARY KEY (device_id, kind, item_key)
);

ALTER TABLE device_hardware_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE device_hardware_items FORCE ROW LEVEL SECURITY;
CREATE POLICY device_hardware_items_read ON device_hardware_items FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
CREATE POLICY device_hardware_items_write ON device_hardware_items FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON device_hardware_items TO easyrmm_app;

-- The two alert kinds' shared policies. Only uncorrected hardware errors are
-- on: they are as serious as a failing disk. A worn battery is each MSP's
-- call, as a worn disk is. A name an administrator already uses is tried once
-- more with " (hardware)" appended.
SELECT set_config('easyrmm.scope_all', 'on', true);
WITH wanted (name, description, kind, threshold, minutes, severity, enabled) AS (VALUES
    ('Hardware errors', 'The computer has had at least this many uncorrected hardware errors: memory errors counted by the kernel since it started, or Windows hardware error events of the last 7 days.', 'hardware_errors', 1, 30, 'critical', true),
    ('Battery worn out', 'A battery has lost at least this percentage of its design capacity.', 'battery', 40, 30, 'warning', false)
), first AS (
    INSERT INTO alert_policies (name, description, kind, threshold, minutes, severity, enabled)
    SELECT name, description, kind, threshold, minutes, severity, enabled FROM wanted
    ON CONFLICT DO NOTHING
    RETURNING kind
)
INSERT INTO alert_policies (name, description, kind, threshold, minutes, severity, enabled)
SELECT name || ' (hardware)', description, kind, threshold, minutes, severity, enabled
FROM wanted WHERE kind NOT IN (SELECT kind FROM first)
ON CONFLICT DO NOTHING;

-- +goose Down
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM alerts WHERE kind IN ('battery', 'hardware_errors');
DELETE FROM alert_policies WHERE kind IN ('battery', 'hardware_errors');
DROP TABLE device_hardware_items;

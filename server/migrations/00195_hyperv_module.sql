-- Hyper-V management module (ADR-0099): the module name the toggle, snapshot and alert tables accept.
-- The list is 00114's with 'hyperv' added.

-- +goose Up

ALTER TABLE windows_module_settings DROP CONSTRAINT windows_module_settings_module_check;
ALTER TABLE windows_module_settings ADD CONSTRAINT windows_module_settings_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv'));
ALTER TABLE windows_module_snapshots DROP CONSTRAINT windows_module_snapshots_module_check;
ALTER TABLE windows_module_snapshots ADD CONSTRAINT windows_module_snapshots_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv'));
ALTER TABLE alert_policies DROP CONSTRAINT alert_policies_module_check;
ALTER TABLE alert_policies ADD CONSTRAINT alert_policies_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv'));

-- The default policy of the Hyper-V log detection (ADR-0060, ADR-0099), shared and off until proven on a real host.
-- A name an administrator already uses is tried once more with " (logs)", as 00147 does.
SELECT set_config('easyrmm.scope_all', 'on', true);
WITH wanted (name, description, check_name, threshold, minutes, severity, enabled) AS (VALUES
    ('Hyper-V virtual machine crashed', 'A virtual machine was reset after a triple fault (18560) or its guest reported a fatal error (18590). Off until proven on a real host.', 'hyperv_vm_crashed', NULL::integer, 1, 'warning', false)
), first AS (
    INSERT INTO alert_policies (name, description, kind, check_name, threshold, minutes, severity, enabled)
    SELECT name, description, 'log', check_name, threshold, minutes, severity, enabled FROM wanted
    ON CONFLICT DO NOTHING
    RETURNING check_name
)
INSERT INTO alert_policies (name, description, kind, check_name, threshold, minutes, severity, enabled)
SELECT name || ' (logs)', description, 'log', check_name, threshold, minutes, severity, enabled
FROM wanted WHERE check_name NOT IN (SELECT check_name FROM first)
ON CONFLICT DO NOTHING;

-- +goose Down

-- The tables force row level security; the deletes must see every organization's rows.
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM alerts WHERE kind = 'log' AND check_name = 'hyperv_vm_crashed';
DELETE FROM alert_policies WHERE kind = 'log' AND check_name = 'hyperv_vm_crashed';
DELETE FROM alert_policies WHERE module = 'hyperv';
DELETE FROM windows_module_snapshots WHERE module = 'hyperv';
DELETE FROM windows_module_settings WHERE module = 'hyperv';
ALTER TABLE alert_policies DROP CONSTRAINT alert_policies_module_check;
ALTER TABLE alert_policies ADD CONSTRAINT alert_policies_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall'));
ALTER TABLE windows_module_snapshots DROP CONSTRAINT windows_module_snapshots_module_check;
ALTER TABLE windows_module_snapshots ADD CONSTRAINT windows_module_snapshots_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall'));
ALTER TABLE windows_module_settings DROP CONSTRAINT windows_module_settings_module_check;
ALTER TABLE windows_module_settings ADD CONSTRAINT windows_module_settings_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall'));

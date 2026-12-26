-- The role modules AD FS (ADR-0137), Network Policy Server (ADR-0138), AD LDS (ADR-0139) and AD RMS (ADR-0140):
-- their names are accepted by the toggle, snapshot and alert tables. The list is 00201's with the four added.

-- +goose Up
ALTER TABLE windows_module_settings DROP CONSTRAINT windows_module_settings_module_check;
ALTER TABLE windows_module_settings ADD CONSTRAINT windows_module_settings_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv', 'linux_ssh', 'adfs', 'nps', 'adlds', 'adrms'));
ALTER TABLE windows_module_snapshots DROP CONSTRAINT windows_module_snapshots_module_check;
ALTER TABLE windows_module_snapshots ADD CONSTRAINT windows_module_snapshots_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv', 'linux_ssh', 'adfs', 'nps', 'adlds', 'adrms'));
ALTER TABLE alert_policies DROP CONSTRAINT alert_policies_module_check;
ALTER TABLE alert_policies ADD CONSTRAINT alert_policies_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv', 'linux_ssh', 'adfs', 'nps', 'adlds', 'adrms'));

-- +goose Down

-- The tables force row level security; the deletes must see every organization's rows.
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM alert_policies WHERE module IN ('adfs', 'nps', 'adlds', 'adrms');
DELETE FROM windows_module_snapshots WHERE module IN ('adfs', 'nps', 'adlds', 'adrms');
DELETE FROM windows_module_settings WHERE module IN ('adfs', 'nps', 'adlds', 'adrms');
ALTER TABLE alert_policies DROP CONSTRAINT alert_policies_module_check;
ALTER TABLE alert_policies ADD CONSTRAINT alert_policies_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv', 'linux_ssh'));
ALTER TABLE windows_module_snapshots DROP CONSTRAINT windows_module_snapshots_module_check;
ALTER TABLE windows_module_snapshots ADD CONSTRAINT windows_module_snapshots_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv', 'linux_ssh'));
ALTER TABLE windows_module_settings DROP CONSTRAINT windows_module_settings_module_check;
ALTER TABLE windows_module_settings ADD CONSTRAINT windows_module_settings_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv', 'linux_ssh'));

-- The module and native job kinds the firewall wizard, the Windows change jobs and the Linux SSH framework (WP-M1) add, in one place:
-- the module name 'linux_ssh' the toggle, snapshot and alert tables accept (the list is 00195's with it added), and three native job
-- kinds: linux_ssh (the keep, revert and status jobs of an sshd or host-key change, ADR-0102), windows_firewall (the Windows firewall
-- wizard's preview, apply and undo, ADR-0101) and windows_change (the keep, revert and status jobs of a change to a Windows computer,
-- ADR-0101 section 2.4). The jobs list is 00196's with those three added.

-- +goose Up

ALTER TABLE windows_module_settings DROP CONSTRAINT windows_module_settings_module_check;
ALTER TABLE windows_module_settings ADD CONSTRAINT windows_module_settings_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv', 'linux_ssh'));
ALTER TABLE windows_module_snapshots DROP CONSTRAINT windows_module_snapshots_module_check;
ALTER TABLE windows_module_snapshots ADD CONSTRAINT windows_module_snapshots_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv', 'linux_ssh'));
ALTER TABLE alert_policies DROP CONSTRAINT alert_policies_module_check;
ALTER TABLE alert_policies ADD CONSTRAINT alert_policies_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv', 'linux_ssh'));

-- The kind of the keep, revert and status jobs of an sshd or host-key change (ADR-0102): a native kind.
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs DROP CONSTRAINT jobs_native_kind;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change')),
    ADD CONSTRAINT jobs_native_kind CHECK ((kind IN ('linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change')) = (native IS NOT NULL));

-- +goose Down

-- The tables force row level security; the deletes must see every organization's rows.
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM jobs WHERE kind IN ('linux_ssh', 'windows_firewall', 'windows_change');
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs DROP CONSTRAINT jobs_native_kind;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest', 'agent_restart')),
    ADD CONSTRAINT jobs_native_kind CHECK ((kind IN ('linux_firewall', 'disk_selftest', 'agent_restart')) = (native IS NOT NULL));
DELETE FROM alert_policies WHERE module = 'linux_ssh';
DELETE FROM windows_module_snapshots WHERE module = 'linux_ssh';
DELETE FROM windows_module_settings WHERE module = 'linux_ssh';
ALTER TABLE alert_policies DROP CONSTRAINT alert_policies_module_check;
ALTER TABLE alert_policies ADD CONSTRAINT alert_policies_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv'));
ALTER TABLE windows_module_snapshots DROP CONSTRAINT windows_module_snapshots_module_check;
ALTER TABLE windows_module_snapshots ADD CONSTRAINT windows_module_snapshots_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv'));
ALTER TABLE windows_module_settings DROP CONSTRAINT windows_module_settings_module_check;
ALTER TABLE windows_module_settings ADD CONSTRAINT windows_module_settings_module_check
    CHECK (module IN ('defender', 'active_directory', 'certificate_authority', 'dns', 'dhcp', 'file_shares', 'print', 'windows_backup', 'bitlocker', 'group_policy', 'ntp', 'laps', 'winrm', 'windows_firewall', 'hyperv'));

-- The hidden job kind of a package search on a computer (WP-S2): software_search runs EasyRMM's own search script
-- (apt-cache, dnf, Chocolatey or winget) like a software job, is not shown in the Jobs list, and is removed a minute
-- after its run ends. It is a script kind, so it carries no native payload. The jobs list is 00201's with it added.
-- (Numbered in WP-S2's range 96520; the release integrator renumbers it.)

-- +goose Up
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change', 'software_search'));

-- +goose Down
-- The tables force row level security; the delete must see every organization's rows.
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM jobs WHERE kind = 'software_search';
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change'));

-- Windows firewall policy wizard (ADR-0101, FW3W): a native job kind, windows_firewall, for the wizard's preview, apply, undo, keep,
-- revert and status jobs. Its payload (the native column) is {"action", "opId", "specSha", "spec", "undoes"}. The job's script, signature,
-- delivery, audit record and retention are the jobs package's, as for the Linux firewall (00115) and the agent restart (00196).
--
-- The integrator merges this with any other migration that rewrites these two constraints (the SSH kind, linux_ssh): the lists are
-- the full lists at the base this was built on.

-- +goose Up
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs DROP CONSTRAINT jobs_native_kind;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest', 'agent_restart', 'windows_firewall')),
    ADD CONSTRAINT jobs_native_kind CHECK ((kind IN ('linux_firewall', 'disk_selftest', 'agent_restart', 'windows_firewall')) = (native IS NOT NULL));

-- +goose Down
DELETE FROM jobs WHERE kind = 'windows_firewall';
ALTER TABLE jobs DROP CONSTRAINT jobs_native_kind;
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest', 'agent_restart')),
    ADD CONSTRAINT jobs_native_kind CHECK ((kind IN ('linux_firewall', 'disk_selftest', 'agent_restart')) = (native IS NOT NULL));

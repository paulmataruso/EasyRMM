-- Restart agent: a native job kind, agent_restart, that asks the EasyRMM agent on
-- a Windows or Linux computer to restart itself through the system's service
-- manager. Its payload (the native column) is {"requestedBy": ...}. The job's
-- script, signature, delivery, audit record and retention are the jobs
-- package's, as for the drive self-tests (00135).

-- +goose Up
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs DROP CONSTRAINT jobs_native_kind;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest', 'agent_restart')),
    ADD CONSTRAINT jobs_native_kind CHECK ((kind IN ('linux_firewall', 'disk_selftest', 'agent_restart')) = (native IS NOT NULL));

-- +goose Down
DELETE FROM jobs WHERE kind = 'agent_restart';
ALTER TABLE jobs DROP CONSTRAINT jobs_native_kind;
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest')),
    ADD CONSTRAINT jobs_native_kind CHECK ((kind IN ('linux_firewall', 'disk_selftest')) = (native IS NOT NULL));

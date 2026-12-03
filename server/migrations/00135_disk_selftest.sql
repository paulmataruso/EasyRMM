-- Drive self-tests (ADR-0065, slice 7): a native job kind, disk_selftest, that
-- starts a SMART short or extended self-test on a Linux computer's disk, or
-- reads its self-test log. Its payload (the native column) is
-- {"action","disk"}. Nothing else changes: the job's script, signature,
-- delivery, audit record and retention are the jobs package's, as for the
-- Linux firewall (00115).

-- +goose Up
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs DROP CONSTRAINT jobs_native_kind;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest')),
    ADD CONSTRAINT jobs_native_kind CHECK ((kind IN ('linux_firewall', 'disk_selftest')) = (native IS NOT NULL));

-- +goose Down
DELETE FROM jobs WHERE kind = 'disk_selftest';
ALTER TABLE jobs DROP CONSTRAINT jobs_native_kind;
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall')),
    ADD CONSTRAINT jobs_native_kind CHECK ((kind = 'linux_firewall') = (native IS NOT NULL));

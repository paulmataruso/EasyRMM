-- ADR-0068, slices 4 and 6: the event viewer's second kind of job,
-- eventlog_manage, which changes a Windows event log's settings or clears it
-- through the same builtin of the agent. Its input and result hold settings,
-- never events, and are kept as long as other changes' (the configured output
-- retention). This migration only admits the kind: reading a result and an
-- input goes through the functions of 00075, which pass any other kind on to
-- F2's generic ones, and the kind's own permission is the caller's read scope.

-- +goose Up
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs DROP CONSTRAINT jobs_builtin_kind;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall')),
    ADD CONSTRAINT jobs_builtin_kind CHECK ((executor = 'builtin') = (kind IN ('registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage')));

-- +goose Down
DELETE FROM jobs WHERE kind = 'eventlog_manage';
ALTER TABLE jobs DROP CONSTRAINT jobs_builtin_kind;
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'maintenance', 'linux_firewall')),
    ADD CONSTRAINT jobs_builtin_kind CHECK ((executor = 'builtin') = (kind IN ('registry_query', 'registry_change', 'eventlog_query')));

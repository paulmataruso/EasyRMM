-- Linux firewall management (ADR-0090): a job kind whose script and result
-- another package owns, per-organization rule templates, what the last job
-- found on each device, and how far the device is from its template.

-- +goose Up

-- native holds the payload of a job of a kind another package owns: for
-- linux_firewall, {"action","templateId","mode"} for the result's reader.
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'maintenance', 'linux_firewall')),
    ADD COLUMN native jsonb,
    ADD CONSTRAINT jobs_native_kind CHECK ((kind = 'linux_firewall') = (native IS NOT NULL)),
    ADD CONSTRAINT jobs_native_object CHECK (native IS NULL OR jsonb_typeof(native) = 'object');
-- The server's role reads every jobs column but the arguments (ADR-0063).
GRANT SELECT (native) ON jobs TO easyrmm_app;

-- A template is an organization's firewall rules for one backend. rules is
-- a JSON array of at most 64 rules {action, direction, protocol, port,
-- address, zone, comment}, checked by the server.
CREATE TABLE linux_firewall_templates (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    name            text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 80),
    backend         text NOT NULL CHECK (backend IN ('nftables', 'iptables', 'ufw', 'firewalld')),
    rules           jsonb NOT NULL CHECK (jsonb_typeof(rules) = 'array' AND jsonb_array_length(rules) <= 64),
    created_by      uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX linux_firewall_templates_name_key ON linux_firewall_templates (organization_id, lower(name));

-- What the last job found on a device: the backend, its rules, chains and
-- ufw profiles, and the template assigned to it. A row exists once a job
-- has reported or a template was assigned (checked_at is then NULL).
CREATE TABLE linux_firewall_snapshots (
    device_id    uuid PRIMARY KEY REFERENCES devices (id) ON DELETE CASCADE,
    backend      text NOT NULL DEFAULT 'unknown' CHECK (backend IN ('unknown', 'none', 'nftables', 'iptables', 'ufw', 'firewalld')),
    layer        text NOT NULL DEFAULT '',
    active       boolean NOT NULL DEFAULT false,
    version      text NOT NULL DEFAULT '',
    persistent   boolean,
    available    jsonb NOT NULL DEFAULT '[]' CHECK (jsonb_typeof(available) = 'array'),
    rules        jsonb NOT NULL DEFAULT '[]' CHECK (jsonb_typeof(rules) = 'array'),
    chains       jsonb NOT NULL DEFAULT '[]' CHECK (jsonb_typeof(chains) = 'array'),
    app_profiles jsonb NOT NULL DEFAULT '[]' CHECK (jsonb_typeof(app_profiles) = 'array'),
    rules_at     timestamptz,
    template_id  uuid REFERENCES linux_firewall_templates (id) ON DELETE SET NULL,
    job_id       uuid REFERENCES jobs (id) ON DELETE SET NULL,
    checked_at   timestamptz
);
CREATE INDEX linux_firewall_snapshots_template ON linux_firewall_snapshots (template_id) WHERE template_id IS NOT NULL;

-- How a device compares with its template as of the last check: items has
-- one {index, present, error?} per template rule, extras the tags of rules
-- EasyRMM added that the template no longer holds.
CREATE TABLE linux_firewall_drift (
    device_id   uuid PRIMARY KEY REFERENCES devices (id) ON DELETE CASCADE,
    template_id uuid REFERENCES linux_firewall_templates (id) ON DELETE CASCADE,
    status      text NOT NULL CHECK (status IN ('in_sync', 'drifted')),
    missing     integer NOT NULL CHECK (missing >= 0),
    items       jsonb NOT NULL CHECK (jsonb_typeof(items) = 'array'),
    extras      jsonb NOT NULL DEFAULT '[]' CHECK (jsonb_typeof(extras) = 'array'),
    job_id      uuid REFERENCES jobs (id) ON DELETE SET NULL,
    checked_at  timestamptz NOT NULL
);

-- Templates: read within the organization (a site's people see their
-- organization's), written at the organization level.
ALTER TABLE linux_firewall_templates ENABLE ROW LEVEL SECURITY;
ALTER TABLE linux_firewall_templates FORCE ROW LEVEL SECURITY;
CREATE POLICY linux_firewall_templates_read ON linux_firewall_templates FOR SELECT USING (
    easyrmm_scope_all()
    OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
    OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_read_orgs'))
    OR EXISTS (SELECT 1 FROM sites s WHERE s.organization_id = linux_firewall_templates.organization_id
               AND s.id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))
);
CREATE POLICY linux_firewall_templates_insert ON linux_firewall_templates FOR INSERT WITH CHECK (
    easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
);
CREATE POLICY linux_firewall_templates_update ON linux_firewall_templates FOR UPDATE
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')));
CREATE POLICY linux_firewall_templates_delete ON linux_firewall_templates FOR DELETE USING (
    easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
);
GRANT SELECT, INSERT, UPDATE, DELETE ON linux_firewall_templates TO easyrmm_app;

-- Snapshots and drift are visible through their device, whose own policy
-- decides; job results and assignments are written with the system scope.
ALTER TABLE linux_firewall_snapshots ENABLE ROW LEVEL SECURITY;
ALTER TABLE linux_firewall_snapshots FORCE ROW LEVEL SECURITY;
CREATE POLICY linux_firewall_snapshots_read ON linux_firewall_snapshots FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
CREATE POLICY linux_firewall_snapshots_write ON linux_firewall_snapshots FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON linux_firewall_snapshots TO easyrmm_app;

ALTER TABLE linux_firewall_drift ENABLE ROW LEVEL SECURITY;
ALTER TABLE linux_firewall_drift FORCE ROW LEVEL SECURITY;
CREATE POLICY linux_firewall_drift_read ON linux_firewall_drift FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
CREATE POLICY linux_firewall_drift_write ON linux_firewall_drift FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON linux_firewall_drift TO easyrmm_app;

-- +goose Down
DROP TABLE linux_firewall_drift;
DROP TABLE linux_firewall_snapshots;
DROP TABLE linux_firewall_templates;
DELETE FROM jobs WHERE kind = 'linux_firewall';
ALTER TABLE jobs
    DROP CONSTRAINT jobs_native_object,
    DROP CONSTRAINT jobs_native_kind,
    DROP COLUMN native,
    DROP CONSTRAINT jobs_kind_check,
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'maintenance'));

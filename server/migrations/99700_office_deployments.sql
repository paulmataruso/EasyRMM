-- Office deployments and install-on-check-in (ADR-0107 candidate; the number is the integrator's).
--
-- office_deployments: a saved Office choice with a scope (organization, site or device
--   group), a source (Microsoft's CDN or EasyRMM's own copy), and the switch that installs it on
--   new computers at their check-in.
-- office_payloads: the server's copy of one channel build's Click-to-Run files (the "From EasyRMM"
--   source). Public Microsoft content, so no tenant scope; only the server touches the table.
-- software_policies.auto_install: the policy installs its package on a computer's check-in.
-- auto_install_state: what the check-in engine did for one computer and one policy or deployment, which
--   is what keeps a failing install from repeating (attempts and the next time it may try).

-- +goose Up
ALTER TABLE software_policies ADD COLUMN auto_install boolean NOT NULL DEFAULT false;

CREATE TABLE office_payloads (
    id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    channel      text NOT NULL,
    edition      text NOT NULL CHECK (edition IN ('32', '64')),
    build        text NOT NULL CHECK (build ~ '^16\.0\.[0-9]{4,6}\.[0-9]{4,6}$'),
    languages    text[] NOT NULL CHECK (cardinality(languages) BETWEEN 1 AND 10),
    state        text NOT NULL DEFAULT 'queued' CHECK (state IN ('queued', 'downloading', 'ready', 'failed')),
    -- [{name, size, sha256}] of the files kept; filled when the download ends.
    files        jsonb NOT NULL DEFAULT '[]'::jsonb,
    total_bytes  bigint NOT NULL DEFAULT 0,
    done_bytes   bigint NOT NULL DEFAULT 0,
    error        text NOT NULL DEFAULT '',
    created_at   timestamptz NOT NULL DEFAULT now(),
    updated_at   timestamptz NOT NULL DEFAULT now(),
    last_used_at timestamptz NOT NULL DEFAULT now(),
    UNIQUE (channel, edition, build, languages)
);
GRANT SELECT, INSERT, UPDATE, DELETE ON office_payloads TO easyrmm_app;

CREATE TABLE office_deployments (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL,
    name            text NOT NULL CHECK (length(name) BETWEEN 1 AND 200),
    scope           text NOT NULL CHECK (scope IN ('org', 'site', 'group')),
    site_id         uuid,
    group_id        uuid,
    -- office.Request: products, channel, edition, languages, excluded apps, activation (signin or kms with host and port), source.
    config          jsonb NOT NULL CHECK (jsonb_typeof(config) = 'object'),
    -- 'microsoft' or 'easyrmm' (also inside config; kept here to list and filter).
    source          text NOT NULL DEFAULT 'microsoft' CHECK (source IN ('microsoft', 'easyrmm')),
    -- Install on new computers when they check in. Off by default: an operator presses Install.
    auto_install    boolean NOT NULL DEFAULT false,
    enabled         boolean NOT NULL DEFAULT true,
    created_by      uuid REFERENCES users (id) ON DELETE SET NULL,
    updated_by      uuid REFERENCES users (id) ON DELETE SET NULL,
    last_installed_at timestamptz,
    last_installed_devices integer CHECK (last_installed_devices >= 0),
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    CHECK ((scope = 'org' AND site_id IS NULL AND group_id IS NULL)
        OR (scope = 'site' AND site_id IS NOT NULL AND group_id IS NULL)
        OR (scope = 'group' AND site_id IS NOT NULL AND group_id IS NOT NULL)),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE,
    FOREIGN KEY (site_id, group_id) REFERENCES device_groups (site_id, id) ON DELETE CASCADE
);
CREATE UNIQUE INDEX office_deployments_name_key ON office_deployments (organization_id, lower(name));
CREATE TRIGGER office_deployments_touch BEFORE UPDATE ON office_deployments
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

ALTER TABLE office_deployments ENABLE ROW LEVEL SECURITY;
ALTER TABLE office_deployments FORCE ROW LEVEL SECURITY;
CREATE POLICY office_deployments_tenant ON office_deployments
    USING (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    );
GRANT SELECT, INSERT, UPDATE, DELETE ON office_deployments TO easyrmm_app;

CREATE TABLE auto_install_state (
    device_id       uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    kind            text NOT NULL CHECK (kind IN ('policy', 'office')),
    ref_id          uuid NOT NULL,
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    job_id          uuid,
    attempts        integer NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    last_attempt_at timestamptz,
    next_attempt_at timestamptz,
    -- One sentence about the last attempt or why none was made.
    note            text NOT NULL DEFAULT '',
    updated_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (device_id, kind, ref_id)
);
CREATE INDEX auto_install_state_ref_idx ON auto_install_state (kind, ref_id);

ALTER TABLE auto_install_state ENABLE ROW LEVEL SECURITY;
ALTER TABLE auto_install_state FORCE ROW LEVEL SECURITY;
CREATE POLICY auto_install_state_tenant ON auto_install_state
    USING (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    );
GRANT SELECT, INSERT, UPDATE, DELETE ON auto_install_state TO easyrmm_app;

-- +goose Down
DROP TABLE auto_install_state;
DROP TABLE office_deployments;
DROP TABLE office_payloads;
ALTER TABLE software_policies DROP COLUMN auto_install;

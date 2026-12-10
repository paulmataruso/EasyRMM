-- Backing up and restoring a certificate authority (ADR-0103, package C2).
--
-- A backup's parts are files on the server (<data>/ca-backups/<org>/<backup>/), never rows. A backup that holds the
-- CA key has a password; the password is a credential of kind ca_backup, sealed to the organization's credential key
-- on the CA's computer, and nothing here holds it in plain text. The tables outlive the computer: a removed device's
-- backups stay listed (device_id becomes NULL), and a policy goes with its device.

-- +goose Up

CREATE TABLE ca_backup_policies (
    device_id       uuid PRIMARY KEY REFERENCES devices (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    ca_name         text NOT NULL CHECK (length(ca_name) BETWEEN 1 AND 128),
    enabled         boolean NOT NULL,
    -- internal/schedule's JSON, in the site's time zone.
    schedule        jsonb NOT NULL,
    -- No default: the key is included or left out on purpose.
    include_key     boolean NOT NULL,
    keep_count      integer NOT NULL CHECK (keep_count BETWEEN 1 AND 90),
    local_copies    integer NOT NULL CHECK (local_copies BETWEEN 0 AND 3),
    next_run_at     timestamptz,
    last_run_at     timestamptz,
    updated_by      text NOT NULL DEFAULT '',
    updated_at      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE ca_backups (
    id                     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id        uuid NOT NULL,
    site_id                uuid NOT NULL,
    device_id              uuid REFERENCES devices (id) ON DELETE SET NULL,
    device_name            text NOT NULL,
    ca_name                text NOT NULL,
    ca_thumbprint          text NOT NULL DEFAULT '',
    ca_cert_hashes         text[] NOT NULL DEFAULT '{}',
    ca_type                text NOT NULL DEFAULT '',
    host_name              text NOT NULL DEFAULT '',
    os_build               text NOT NULL DEFAULT '',
    include_key            boolean NOT NULL,
    key_provider           text NOT NULL DEFAULT '',
    crl_number             bigint,
    backup_time            timestamptz,
    -- running: the job is out; received: the result is in and the files wait for the server's copy; ready: kept;
    -- failed: ended without a backup.
    status                 text NOT NULL CHECK (status IN ('running', 'received', 'ready', 'failed')),
    reason                 text NOT NULL DEFAULT '',
    trigger                text NOT NULL CHECK (trigger IN ('scheduled', 'manual')),
    local_copies           integer NOT NULL DEFAULT 0 CHECK (local_copies BETWEEN 0 AND 3),
    job_id                 uuid,
    run_id                 uuid,
    parts                  jsonb NOT NULL DEFAULT '[]',
    size                   bigint NOT NULL DEFAULT 0,
    manifest               jsonb NOT NULL DEFAULT '{}',
    -- The password's credential (kind ca_backup): null without the key. The credential is deleted with the backup.
    password_credential_id uuid,
    -- The password as the computer sealed it, kept only until its credential is stored.
    sealed_password        jsonb,
    structure_verified_at  timestamptz,
    key_verified_at        timestamptz,
    verify_note            text NOT NULL DEFAULT '',
    -- The verify run in flight ('structure' or 'key'), if any.
    verify_run_id          uuid,
    verify_kind            text CHECK (verify_kind IN ('structure', 'key')),
    started_by             text NOT NULL DEFAULT '',
    created_at             timestamptz NOT NULL DEFAULT now(),
    completed_at           timestamptz,
    CHECK (include_key OR password_credential_id IS NULL)
);
CREATE INDEX ca_backups_device_idx ON ca_backups (device_id, created_at DESC);
CREATE INDEX ca_backups_org_idx ON ca_backups (organization_id, created_at DESC);
CREATE INDEX ca_backups_open_idx ON ca_backups (status) WHERE status IN ('running', 'received');
CREATE UNIQUE INDEX ca_backups_run_idx ON ca_backups (run_id) WHERE run_id IS NOT NULL;

CREATE TABLE ca_restores (
    id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL,
    site_id       uuid NOT NULL,
    backup_id     uuid REFERENCES ca_backups (id) ON DELETE SET NULL,
    device_id     uuid REFERENCES devices (id) ON DELETE SET NULL,
    device_name   text NOT NULL,
    ca_name       text NOT NULL,
    kind          text NOT NULL CHECK (kind IN ('in_place', 'rebuilt')),
    status        text NOT NULL CHECK (status IN ('running', 'succeeded', 'rolled_back', 'failed')),
    options       jsonb NOT NULL DEFAULT '{}',
    journal       jsonb NOT NULL DEFAULT '[]',
    -- {imported, revoked, failed[]}
    reapplied     jsonb NOT NULL DEFAULT '{}',
    reason        text NOT NULL DEFAULT '',
    job_id        uuid,
    run_id        uuid,
    -- The restore_status run in flight, and when the journal was last asked for.
    status_run_id uuid,
    polled_at     timestamptz,
    created_by    text NOT NULL DEFAULT '',
    created_at    timestamptz NOT NULL DEFAULT now(),
    finished_at   timestamptz
);
CREATE INDEX ca_restores_device_idx ON ca_restores (device_id, created_at DESC);
CREATE UNIQUE INDEX ca_restores_one_open_idx ON ca_restores (device_id) WHERE status = 'running';
CREATE UNIQUE INDEX ca_restores_run_idx ON ca_restores (run_id) WHERE run_id IS NOT NULL;

-- A one-use download link: it is good for five minutes, for the session that asked, and its token is kept as a hash.
CREATE TABLE ca_backup_links (
    token_hash      bytea PRIMARY KEY,
    backup_id       uuid NOT NULL REFERENCES ca_backups (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL,
    user_id         uuid NOT NULL,
    session_id      uuid NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    expires_at      timestamptz NOT NULL,
    used_at         timestamptz
);
CREATE INDEX ca_backup_links_expires_idx ON ca_backup_links (expires_at);

-- A second person's approval, where the organization has the two-person rule on. It covers one download link or one
-- showing of the password of one key-bearing backup, within an hour of the decision.
CREATE TABLE ca_backup_approvals (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL,
    backup_id       uuid NOT NULL REFERENCES ca_backups (id) ON DELETE CASCADE,
    purpose         text NOT NULL CHECK (purpose IN ('download', 'password')),
    requested_by    uuid NOT NULL,
    requested_label text NOT NULL DEFAULT '',
    reason          text NOT NULL CHECK (length(reason) BETWEEN 1 AND 200),
    state           text NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'approved', 'denied', 'used')),
    decided_by      uuid,
    decided_label   text NOT NULL DEFAULT '',
    decided_at      timestamptz,
    created_at      timestamptz NOT NULL DEFAULT now(),
    expires_at      timestamptz NOT NULL,
    CHECK (decided_by IS NULL OR decided_by <> requested_by)
);
CREATE INDEX ca_backup_approvals_backup_idx ON ca_backup_approvals (backup_id, created_at DESC);

-- Row-level security: by organization and site, so that rows outlive their computers.
ALTER TABLE ca_backup_policies ENABLE ROW LEVEL SECURITY;
ALTER TABLE ca_backup_policies FORCE ROW LEVEL SECURITY;
CREATE POLICY ca_backup_policies_tenant ON ca_backup_policies
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
           OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
           OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')));
ALTER TABLE ca_backups ENABLE ROW LEVEL SECURITY;
ALTER TABLE ca_backups FORCE ROW LEVEL SECURITY;
CREATE POLICY ca_backups_tenant ON ca_backups
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
           OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
           OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')));
ALTER TABLE ca_restores ENABLE ROW LEVEL SECURITY;
ALTER TABLE ca_restores FORCE ROW LEVEL SECURITY;
CREATE POLICY ca_restores_tenant ON ca_restores
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
           OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
           OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')));
-- Links and approvals are read and written by the service on its own, after it has checked the caller.
ALTER TABLE ca_backup_links ENABLE ROW LEVEL SECURITY;
ALTER TABLE ca_backup_links FORCE ROW LEVEL SECURITY;
CREATE POLICY ca_backup_links_system ON ca_backup_links FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
ALTER TABLE ca_backup_approvals ENABLE ROW LEVEL SECURITY;
ALTER TABLE ca_backup_approvals FORCE ROW LEVEL SECURITY;
CREATE POLICY ca_backup_approvals_system ON ca_backup_approvals FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());

GRANT SELECT, INSERT, UPDATE, DELETE ON ca_backup_policies, ca_backups, ca_restores, ca_backup_links, ca_backup_approvals TO easyrmm_app;

-- The server's alerts of the backups: one open alert per computer, kind and subject.
CREATE UNIQUE INDEX alerts_ca_backup_key ON alerts (device_id, kind, subject)
    WHERE kind IN ('ca_backup_failed', 'ca_backup_overdue', 'ca_backup_key_download', 'ca_backup_password_shown') AND status <> 'resolved';

-- +goose Down

SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM alerts WHERE kind IN ('ca_backup_failed', 'ca_backup_overdue', 'ca_backup_key_download', 'ca_backup_password_shown');
DROP INDEX alerts_ca_backup_key;
DROP TABLE ca_backup_approvals;
DROP TABLE ca_backup_links;
DROP TABLE ca_restores;
DROP TABLE ca_backups;
DROP TABLE ca_backup_policies;

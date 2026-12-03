-- Group Policy administrative templates (ADR-0083, section 3, slice 2): the controller's PolicyDefinitions folder (ADMX and
-- ADML files) copied to the server in chunks the console drives, so the console can show each setting as the Group Policy
-- Management Editor does. The files are only ever read on the controller. Every table is written with the system scope
-- only; the service checks gpo.view first.

-- +goose Up
-- A file's content by hash, per organization (a third-party template is one organization's). gz is the file, gzip-compressed.
CREATE TABLE gpo_admx_files (
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    sha256          text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    size_bytes      integer NOT NULL CHECK (size_bytes BETWEEN 0 AND 4194304),
    gz              bytea NOT NULL,
    created_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (organization_id, sha256)
);

-- What each controller's folder held at the last listing: a path under PolicyDefinitions ("x.admx" or "en-US/x.adml"), and
-- the file's hash and size as the controller computed them.
CREATE TABLE gpo_admx_manifest (
    device_id       uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    path            text NOT NULL CHECK (length(path) BETWEEN 5 AND 140),
    sha256          text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    size_bytes      integer NOT NULL CHECK (size_bytes BETWEEN 0 AND 4194304),
    PRIMARY KEY (device_id, path)
);

-- The listing's own facts: where the files came from ("central store" or "controller"), the language, and how many files
-- the controller said it holds, so the console knows when the listing is complete.
CREATE TABLE gpo_admx_syncs (
    device_id       uuid PRIMARY KEY REFERENCES devices (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    source          text NOT NULL CHECK (source IN ('central store', 'controller')),
    lang            text NOT NULL CHECK (length(lang) BETWEEN 2 AND 32),
    languages       text[] NOT NULL DEFAULT '{}',
    lang_found      boolean NOT NULL DEFAULT true,
    total           integer NOT NULL CHECK (total >= 0),
    updated_at      timestamptz NOT NULL DEFAULT now()
);

-- The part of a file that arrived so far, when one file needs more than one chunk.
CREATE TABLE gpo_admx_partial (
    device_id  uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    path       text NOT NULL,
    sha256     text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    total      integer NOT NULL CHECK (total BETWEEN 1 AND 6000000),
    got        text NOT NULL,
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (device_id, path)
);

ALTER TABLE gpo_admx_files ENABLE ROW LEVEL SECURITY;
ALTER TABLE gpo_admx_files FORCE ROW LEVEL SECURITY;
CREATE POLICY gpo_admx_files_system ON gpo_admx_files FOR ALL USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
ALTER TABLE gpo_admx_manifest ENABLE ROW LEVEL SECURITY;
ALTER TABLE gpo_admx_manifest FORCE ROW LEVEL SECURITY;
CREATE POLICY gpo_admx_manifest_system ON gpo_admx_manifest FOR ALL USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
ALTER TABLE gpo_admx_syncs ENABLE ROW LEVEL SECURITY;
ALTER TABLE gpo_admx_syncs FORCE ROW LEVEL SECURITY;
CREATE POLICY gpo_admx_syncs_system ON gpo_admx_syncs FOR ALL USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
ALTER TABLE gpo_admx_partial ENABLE ROW LEVEL SECURITY;
ALTER TABLE gpo_admx_partial FORCE ROW LEVEL SECURITY;
CREATE POLICY gpo_admx_partial_system ON gpo_admx_partial FOR ALL USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON gpo_admx_files, gpo_admx_manifest, gpo_admx_syncs, gpo_admx_partial TO easyrmm_app;

-- +goose Down
DROP TABLE gpo_admx_partial;
DROP TABLE gpo_admx_syncs;
DROP TABLE gpo_admx_manifest;
DROP TABLE gpo_admx_files;

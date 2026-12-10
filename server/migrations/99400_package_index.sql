-- The package index (ADR-0107): the server's own searchable copy of the winget, Chocolatey, apt and dnf package
-- lists, one set of rows per package manager and OS release, so the package picker answers in milliseconds without a
-- computer. Platform-wide data, no tenant column; it holds public package metadata and nothing about customers.
-- Migration 99400 (renumbered by the integrator).

-- +goose Up
-- pg_trgm is a trusted contrib extension of the official PostgreSQL image.
CREATE EXTENSION IF NOT EXISTS pg_trgm;

CREATE TABLE package_index (
    source     text   NOT NULL CHECK (source IN ('winget', 'choco', 'apt', 'dnf')),
    -- 'all' for winget and Chocolatey; '<os id>:<version>' for apt and dnf (ubuntu:24.04, debian:12, fedora:43, almalinux:9).
    release    text   NOT NULL CHECK (release ~ '^[a-z0-9][a-z0-9._:-]{0,39}$'),
    id         text   NOT NULL CHECK (char_length(id) BETWEEN 1 AND 200),
    name       text   NOT NULL DEFAULT '' CHECK (char_length(name) <= 200),
    version    text   NOT NULL DEFAULT '' CHECK (char_length(version) <= 100),
    summary    text   NOT NULL DEFAULT '' CHECK (char_length(summary) <= 300),
    -- Extra words that find the package (a winget moniker, an author).
    extra      text   NOT NULL DEFAULT '' CHECK (char_length(extra) <= 200),
    search     text   GENERATED ALWAYS AS (lower(id || ' ' || name || ' ' || extra)) STORED,
    -- The run that last saw the row: rows of an older run are removed when a run commits.
    generation bigint NOT NULL,
    PRIMARY KEY (source, release, id)
);
CREATE INDEX package_index_search_idx ON package_index USING gin (search gin_trgm_ops);
CREATE INDEX package_index_prefix_idx ON package_index (source, release, lower(id) text_pattern_ops);

CREATE TABLE package_index_state (
    source      text        NOT NULL CHECK (source IN ('winget', 'choco', 'apt', 'dnf')),
    release     text        NOT NULL CHECK (release ~ '^[a-z0-9][a-z0-9._:-]{0,39}$'),
    -- What the upstream said about the data last loaded (ETag, Last-Modified, repo checksums), to skip an unchanged one.
    validators  jsonb       NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(validators) = 'object' AND pg_column_size(validators) <= 8192),
    rows        integer     NOT NULL DEFAULT 0 CHECK (rows >= 0),
    -- When the rows were loaded, and when upstream was last asked (data unchanged or not).
    fetched_at  timestamptz,
    checked_at  timestamptz,
    -- A short sentence for people when the last run failed; empty when it did not.
    error       text        NOT NULL DEFAULT '' CHECK (char_length(error) <= 300),
    PRIMARY KEY (source, release)
);

GRANT SELECT, INSERT, UPDATE, DELETE ON package_index, package_index_state TO easyrmm_app;

-- The "ensure package managers" step (ADR-0107): when the server last started it on a Windows computer, and how many
-- times in a row it ran without both managers working, so a computer that cannot reach the internet is asked
-- less and less often. Server-internal: only the server's own sweep reads and writes it.
CREATE TABLE device_package_manager_attempts (
    device_id    uuid        PRIMARY KEY REFERENCES devices (id) ON DELETE CASCADE,
    attempted_at timestamptz NOT NULL,
    attempts     integer     NOT NULL DEFAULT 1 CHECK (attempts >= 0)
);
ALTER TABLE device_package_manager_attempts ENABLE ROW LEVEL SECURITY;
ALTER TABLE device_package_manager_attempts FORCE ROW LEVEL SECURITY;
CREATE POLICY device_package_manager_attempts_system ON device_package_manager_attempts
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON device_package_manager_attempts TO easyrmm_app;

-- +goose Down
DROP TABLE IF EXISTS device_package_manager_attempts;
DROP TABLE IF EXISTS package_index_state;
DROP TABLE IF EXISTS package_index;

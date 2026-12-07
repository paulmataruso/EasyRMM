-- Files a script run hands back and large inputs it is given (WP-M2, ADR-0068
-- extended to scripts). Both are kept in rows of up to 1 MiB, for a limited
-- time, and are read and written only through the server's own code: there is
-- no route that serves them to a console user. They count against the same
-- deployment limit as the event log's files.

-- +goose Up
CREATE TABLE job_run_files (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    -- 'out' is a file the run uploaded (run_id is set); 'in' is an input the
    -- server stored for the job before delivery (run_id stays empty).
    direction       text NOT NULL CHECK (direction IN ('in', 'out')),
    job_id          uuid NOT NULL REFERENCES jobs (id) ON DELETE CASCADE,
    run_id          uuid REFERENCES job_runs (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    device_id       uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    name            text NOT NULL CHECK (name ~ '^[A-Za-z0-9][A-Za-z0-9._+-]{0,199}$'),
    status          text NOT NULL CHECK (status IN ('uploading', 'ready', 'refused')),
    reason          text NOT NULL DEFAULT '',
    total           integer NOT NULL CHECK (total BETWEEN 1 AND 64),
    size            bigint NOT NULL CHECK (size BETWEEN 1 AND 67108864),
    sha256          text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    created_at      timestamptz NOT NULL DEFAULT now(),
    expires_at      timestamptz NOT NULL,
    CHECK ((direction = 'out') = (run_id IS NOT NULL)),
    UNIQUE (job_id, direction, name)
);
CREATE INDEX job_run_files_run ON job_run_files (run_id) WHERE run_id IS NOT NULL;
CREATE INDEX job_run_files_expires ON job_run_files (expires_at);

CREATE TABLE job_run_file_chunks (
    file_id uuid NOT NULL REFERENCES job_run_files (id) ON DELETE CASCADE,
    idx     integer NOT NULL CHECK (idx >= 0),
    data    bytea NOT NULL CHECK (octet_length(data) BETWEEN 1 AND 1048576),
    PRIMARY KEY (file_id, idx)
);

ALTER TABLE job_run_files ENABLE ROW LEVEL SECURITY;
ALTER TABLE job_run_files FORCE ROW LEVEL SECURITY;
CREATE POLICY job_run_files_all ON job_run_files FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON job_run_files TO easyrmm_app;

ALTER TABLE job_run_file_chunks ENABLE ROW LEVEL SECURITY;
ALTER TABLE job_run_file_chunks FORCE ROW LEVEL SECURITY;
CREATE POLICY job_run_file_chunks_all ON job_run_file_chunks FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON job_run_file_chunks TO easyrmm_app;

-- +goose Down
DROP TABLE IF EXISTS job_run_file_chunks;
DROP TABLE IF EXISTS job_run_files;

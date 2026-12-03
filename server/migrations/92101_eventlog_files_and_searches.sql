-- ADR-0068 slices 2 and 5: files a run hands back (an .evtx of a filter, a file
-- of JSON lines, a clear's backup) and a person's saved searches.
--
-- A file arrives from the agent in signed chunks of 1 MiB (part 'staged'). An
-- .evtx and a backup are kept as they came, once their size and SHA-256 are
-- checked; the server never unpacks them. A file of lines is read line by line
-- by a worker in the server, which writes the checked, compressed output as
-- part 'final' chunks and then drops the staged ones. Files are kept 24 hours.
-- Nothing is in the audit log from here: the records are written by the code.
--
-- Saved searches are a person's own and never hold the text of a search: the
-- policy admits a row only to its owner, who the service names for the
-- transaction (easyrmm.user_id).

-- +goose Up
CREATE TABLE eventlog_files (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    run_id          uuid NOT NULL REFERENCES job_runs (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    device_id       uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    -- asker is the person whose job it was; a file of lines or an .evtx is theirs
    -- alone to download.
    asker_id        uuid,
    name            text NOT NULL CHECK (name ~ '^[A-Za-z0-9][A-Za-z0-9._+-]{0,199}$'),
    kind            text CHECK (kind IN ('evtx', 'jsonl', 'backup')),
    status          text NOT NULL CHECK (status IN ('uploading', 'staged', 'checking', 'ready', 'refused')),
    reason          text NOT NULL DEFAULT '',
    -- total, size and sha256 are what the agent said of the file it sends.
    total           integer NOT NULL CHECK (total BETWEEN 1 AND 65),
    size            bigint NOT NULL CHECK (size BETWEEN 1 AND 67108864),
    sha256          text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    -- final_size, final_sha256 and event_count are those of what a download serves.
    final_size      bigint,
    final_sha256    text CHECK (final_sha256 ~ '^[0-9a-f]{64}$'),
    event_count     bigint,
    check_started_at timestamptz,
    created_at      timestamptz NOT NULL DEFAULT now(),
    expires_at      timestamptz NOT NULL,
    UNIQUE (run_id, name)
);
CREATE INDEX eventlog_files_device_idx ON eventlog_files (device_id, created_at DESC);
CREATE INDEX eventlog_files_check_idx ON eventlog_files (created_at) WHERE status = 'checking';
CREATE INDEX eventlog_files_expiry_idx ON eventlog_files (expires_at);

CREATE TABLE eventlog_file_chunks (
    file_id uuid NOT NULL REFERENCES eventlog_files (id) ON DELETE CASCADE,
    part    text NOT NULL CHECK (part IN ('staged', 'final')),
    idx     integer NOT NULL CHECK (idx >= 0),
    data    bytea NOT NULL CHECK (octet_length(data) BETWEEN 1 AND 1048576),
    PRIMARY KEY (file_id, part, idx)
);

ALTER TABLE eventlog_files ENABLE ROW LEVEL SECURITY;
ALTER TABLE eventlog_files FORCE ROW LEVEL SECURITY;
CREATE POLICY eventlog_files_read ON eventlog_files FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
CREATE POLICY eventlog_files_write ON eventlog_files FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON eventlog_files TO easyrmm_app;

ALTER TABLE eventlog_file_chunks ENABLE ROW LEVEL SECURITY;
ALTER TABLE eventlog_file_chunks FORCE ROW LEVEL SECURITY;
CREATE POLICY eventlog_file_chunks_read ON eventlog_file_chunks FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM eventlog_files f WHERE f.id = file_id));
CREATE POLICY eventlog_file_chunks_write ON eventlog_file_chunks FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON eventlog_file_chunks TO easyrmm_app;

CREATE TABLE eventlog_saved_searches (
    id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id    uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    name       text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 100),
    filter     jsonb NOT NULL CHECK (jsonb_typeof(filter) = 'object'),
    -- has_text says the search had text, which is never kept: it is typed again.
    has_text   boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX eventlog_saved_searches_name_idx ON eventlog_saved_searches (user_id, lower(name));

ALTER TABLE eventlog_saved_searches ENABLE ROW LEVEL SECURITY;
ALTER TABLE eventlog_saved_searches FORCE ROW LEVEL SECURITY;
CREATE POLICY eventlog_saved_searches_owner ON eventlog_saved_searches
    USING (user_id = nullif(current_setting('easyrmm.user_id', true), '')::uuid)
    WITH CHECK (user_id = nullif(current_setting('easyrmm.user_id', true), '')::uuid);
GRANT SELECT, INSERT, DELETE ON eventlog_saved_searches TO easyrmm_app;

-- +goose Down
DROP TABLE IF EXISTS eventlog_saved_searches;
DROP TABLE IF EXISTS eventlog_file_chunks;
DROP TABLE IF EXISTS eventlog_files;

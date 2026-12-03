-- The selection a job was made from (ADR-0064, Targets): an organization, a
-- site or a device group, with its name and what was counted when the job was
-- created. The job keeps its devices; this row is for display and for
-- "Run again". One row per job that was made from a selection.

-- +goose Up
CREATE TABLE job_selections (
    job_id     uuid PRIMARY KEY REFERENCES jobs (id) ON DELETE CASCADE,
    kind       text NOT NULL CHECK (kind IN ('organization', 'site', 'group')),
    target_id  uuid NOT NULL,
    label      text NOT NULL CHECK (length(label) <= 400),
    counts     jsonb NOT NULL CHECK (jsonb_typeof(counts) = 'object')
);
ALTER TABLE job_selections ENABLE ROW LEVEL SECURITY;
ALTER TABLE job_selections FORCE ROW LEVEL SECURITY;
-- Visible through the runs a caller can see, as jobs are.
CREATE POLICY job_selections_read ON job_selections FOR SELECT USING (
    easyrmm_scope_all() OR EXISTS (SELECT 1 FROM job_runs r WHERE r.job_id = job_selections.job_id)
);
CREATE POLICY job_selections_insert ON job_selections FOR INSERT WITH CHECK (true);
GRANT SELECT, INSERT ON job_selections TO easyrmm_app;

-- +goose Down
DROP TABLE job_selections;

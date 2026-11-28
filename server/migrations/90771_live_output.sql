-- Live script output (ADR-0064): the last 64 KiB of a running run's output,
-- posted by the agent while someone watches. Unlogged: it costs no WAL and
-- is empty after a database crash, which only ends the live view early.

-- +goose Up

CREATE UNLOGGED TABLE live_output (
    run_id     uuid PRIMARY KEY REFERENCES job_runs (id) ON DELETE CASCADE,
    tail       text NOT NULL DEFAULT '' CHECK (octet_length(tail) <= 131072),
    position   bigint NOT NULL DEFAULT 0 CHECK (position >= 0),
    updated_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE live_output ENABLE ROW LEVEL SECURITY;
ALTER TABLE live_output FORCE ROW LEVEL SECURITY;
-- A row is visible where its run is (job_runs' own policy applies inside).
CREATE POLICY live_output_tenant ON live_output
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM job_runs r WHERE r.id = live_output.run_id))
    WITH CHECK (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM job_runs r WHERE r.id = live_output.run_id));

GRANT SELECT, INSERT, UPDATE, DELETE ON live_output TO easyrmm_app;

-- +goose Down
DROP TABLE IF EXISTS live_output;

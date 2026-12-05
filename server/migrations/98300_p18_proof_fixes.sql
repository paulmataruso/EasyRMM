-- Fixes from the rc.18 proof run.
--
-- 1. Where a GPO is linked, as last read, kept apart from the module's snapshots. Every change drops the module's snapshots of the
--    controller (ADR-0073), and the approval gate fails closed for a GPO it has no record of, so a second change right after a first
--    one asked for a second person. This row is replaced by every read of the GPO and dropped by a change to its links or by deleting it.
-- 2. Whether an event log run asked for sensitive data, for the view of its result: job_inputs is read only through the functions
--    that check the caller, and the result function does not return the flag, so the view said "sensitive": false for every run.

-- +goose Up
CREATE TABLE gpo_link_state (
    device_id  uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    gpo_id     uuid NOT NULL,
    sensitive  boolean NOT NULL,
    read_at    timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (device_id, gpo_id)
);
ALTER TABLE gpo_link_state ENABLE ROW LEVEL SECURITY;
ALTER TABLE gpo_link_state FORCE ROW LEVEL SECURITY;
CREATE POLICY gpo_link_state_system ON gpo_link_state FOR ALL USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
-- The approval gate reads it under the caller's scope: a controller the caller can see (devices has its own policy).
CREATE POLICY gpo_link_state_read ON gpo_link_state FOR SELECT USING (device_id IN (SELECT id FROM devices));
GRANT SELECT, INSERT, UPDATE, DELETE ON gpo_link_state TO easyrmm_app;

-- The flag only: the caller has been allowed to read the result by easyrmm_eventlog_result before this is asked. A run with no input
-- to say is treated as sensitive when its result is kept, as that function does.
-- +goose StatementBegin
CREATE FUNCTION easyrmm_eventlog_run_sensitive(p_run uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
    SELECT coalesce(ji.input ->> 'sensitive', CASE WHEN jr.result_stored_at IS NOT NULL THEN 'true' ELSE 'false' END) = 'true'
      FROM public.job_runs jr
      LEFT JOIN public.job_inputs ji ON ji.job_id = jr.job_id
     WHERE jr.id = p_run
$$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION easyrmm_eventlog_run_sensitive(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION easyrmm_eventlog_run_sensitive(uuid) TO easyrmm_app;

-- +goose Down
DROP FUNCTION easyrmm_eventlog_run_sensitive(uuid);
DROP TABLE gpo_link_state;

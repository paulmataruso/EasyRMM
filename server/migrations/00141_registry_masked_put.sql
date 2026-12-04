-- The data a person types for a masked registry value is not kept in the
-- change's input (ADR-0067, Masked values): the input holds a reference, and
-- the data goes into registry_masked_values in the transaction that creates the
-- change. A request's role cannot write that table (its policy answers only
-- under the system scope), so this function does it, for a change created in
-- this very transaction and for no other: the job must be a registry change
-- whose row this transaction wrote, with one run that has not started and no
-- masked data yet. The organization, site and device come from that run, never
-- from the caller. Nothing can be read through it. The system scope the
-- store's policy asks for is set for the length of the call only (the
-- loop that writes the rows only, then the caller's scope is put back.

-- +goose Up
-- +goose StatementBegin
CREATE FUNCTION easyrmm_registry_masked_put(p_job uuid, p_rows jsonb)
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    v_scope text := coalesce(current_setting('easyrmm.scope_all', true), '');
    v_run record;
    r jsonb;
    n integer := 0;
BEGIN
    IF jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR jsonb_array_length(p_rows) > 4000 THEN
        RAISE EXCEPTION 'masked rows are not valid' USING ERRCODE = '22023';
    END IF;
    SELECT r2.id AS id, r2.organization_id AS org, r2.site_id AS site, r2.device_id AS device
      INTO v_run
      FROM public.jobs j JOIN public.job_runs r2 ON r2.job_id = j.id
     WHERE j.id = p_job AND j.kind = 'registry_change'
       AND j.xmin = pg_current_xact_id()::xid
       AND r2.status = 'queued'
       AND (SELECT count(*) FROM public.job_runs x WHERE x.job_id = j.id) = 1
       AND NOT EXISTS (SELECT 1 FROM public.registry_masked_values m WHERE m.job_id = j.id);
    IF NOT FOUND THEN
        RAISE EXCEPTION 'not a change created in this transaction' USING ERRCODE = '42501';
    END IF;
    PERFORM set_config('easyrmm.scope_all', 'on', true);
    FOR r IN SELECT * FROM jsonb_array_elements(p_rows) LOOP
        INSERT INTO public.registry_masked_values (id, organization_id, site_id, device_id, job_id, run_id, hive, view, path, value_name, value_type, data)
        VALUES ((r->>'id')::uuid, v_run.org, v_run.site, v_run.device, p_job, v_run.id, r->>'hive', r->>'view',
                ARRAY(SELECT jsonb_array_elements_text(r->'path')), r->>'name', (r->>'type')::integer,
                decode(r->>'data', 'base64'));
        n := n + 1;
    END LOOP;
    PERFORM set_config('easyrmm.scope_all', v_scope, true);
    RETURN n;
END
$$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION easyrmm_registry_masked_put(uuid, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION easyrmm_registry_masked_put(uuid, jsonb) TO easyrmm_app;

-- +goose Down
DROP FUNCTION easyrmm_registry_masked_put(uuid, jsonb);

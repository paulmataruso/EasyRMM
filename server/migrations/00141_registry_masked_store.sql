-- The registry editor's masked store in use (ADR-0067, Masked values and
-- Backup and undo): the data of a masked value that must reach the server (a
-- masked value's backup, and a value revealed from the computer) is kept in
-- registry_masked_values, which the runtime role cannot read. Three functions
-- are the only way to it, and each answers only under the system scope, with
-- the caller's own scopes passed in as the other functions of ADR-0063 do:
--
-- * easyrmm_registry_masked_data: the data for the signed payload of an undo,
--   read when the run is delivered.
-- * easyrmm_registry_reveal: one value for one person, after the caller's
--   permissions and step-up are checked here, recorded as registry.reveal in
--   the same transaction.
-- * easyrmm_registry_data_remove: a change's input, its runs' results and its
--   masked values at once, by someone who is not the change's author,
--   recorded as registry.data_remove.

-- +goose Up
-- +goose StatementBegin
CREATE FUNCTION easyrmm_registry_masked_data(p_ids uuid[])
RETURNS TABLE (id uuid, data bytea)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
    SELECT m.id, m.data
      FROM public.registry_masked_values m
     WHERE public.easyrmm_scope_all() AND m.id = ANY (p_ids) AND m.removed_at IS NULL
$$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION easyrmm_registry_masked_data(uuid[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION easyrmm_registry_masked_data(uuid[]) TO easyrmm_app;

-- A masked value for a person: not_found, forbidden (recorded as denied,
-- bounded), removed, or ok. The caller needs registry.view and
-- job.view_sensitive at the value's site and a session that stepped up; a
-- value read from the computer for a reveal is read only by the person who
-- asked.
-- +goose StatementBegin
CREATE FUNCTION easyrmm_registry_reveal(
    p_id uuid,
    p_read_all boolean, p_read_orgs uuid[], p_read_sites uuid[],
    p_sens_all boolean, p_sens_orgs uuid[], p_sens_sites uuid[],
    p_stepped_up boolean,
    p_at timestamptz, p_actor_type text, p_actor_id uuid, p_actor_label text,
    p_source_ip inet, p_user_agent text
) RETURNS TABLE (outcome text, out_type integer, out_data bytea, out_name text, out_path text[])
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    m record;
    dev text;
    about jsonb;
BEGIN
    IF NOT public.easyrmm_scope_all() THEN
        RETURN QUERY SELECT 'not_found'::text, NULL::integer, NULL::bytea, NULL::text, NULL::text[];
        RETURN;
    END IF;
    SELECT v.id AS id, v.organization_id AS org, v.site_id AS site, v.device_id AS device, v.hive AS hive,
           v.view AS view, v.path AS path, v.value_name AS name, v.value_type AS typ, v.data AS data,
           v.removed_at AS removed, j.kind AS kind, j.created_by AS asker
      INTO m
      FROM public.registry_masked_values v LEFT JOIN public.jobs j ON j.id = v.job_id
     WHERE v.id = p_id;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'not_found'::text, NULL::integer, NULL::bytea, NULL::text, NULL::text[];
        RETURN;
    END IF;
    IF NOT public.easyrmm_job_scope_covers(p_read_all, p_read_orgs, p_read_sites, m.org, m.site) THEN
        RETURN QUERY SELECT 'not_found'::text, NULL::integer, NULL::bytea, NULL::text, NULL::text[];
        RETURN;
    END IF;
    SELECT d.name INTO dev FROM public.devices d WHERE d.id = m.device;
    about := jsonb_build_object('device', dev, 'hive', m.hive, 'view', m.view, 'path', array_to_string(m.path, '\'),
                                'valueName', left(m.name, 1024));
    IF NOT public.easyrmm_job_scope_covers(p_sens_all, p_sens_orgs, p_sens_sites, m.org, m.site)
       OR NOT coalesce(p_stepped_up, false)
       OR (m.kind = 'registry_query' AND m.asker IS DISTINCT FROM p_actor_id) THEN
        PERFORM public.easyrmm_job_refusal(p_at, p_actor_type, p_actor_id, p_actor_label, m.org, m.site, m.device,
            'registry.reveal', 'registry_masked_value', p_id::text, p_source_ip, p_user_agent, about);
        RETURN QUERY SELECT 'forbidden'::text, NULL::integer, NULL::bytea, NULL::text, NULL::text[];
        RETURN;
    END IF;
    IF m.removed IS NOT NULL OR m.data IS NULL THEN
        RETURN QUERY SELECT 'removed'::text, NULL::integer, NULL::bytea, NULL::text, NULL::text[];
        RETURN;
    END IF;
    PERFORM public.easyrmm_audit_append(p_at, p_actor_type, p_actor_id, p_actor_label, m.org, m.site, m.device,
        'registry.reveal', 'registry_masked_value', p_id::text, 'success', p_source_ip, p_user_agent,
        about || jsonb_build_object('type', m.typ, 'size', octet_length(m.data), 'steppedUp', true));
    RETURN QUERY SELECT 'ok'::text, m.typ, m.data, m.name, m.path;
END
$$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION easyrmm_registry_reveal(uuid, boolean, uuid[], uuid[], boolean, uuid[], uuid[], boolean, timestamptz, text, uuid, text, inet, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION easyrmm_registry_reveal(uuid, boolean, uuid[], uuid[], boolean, uuid[], uuid[], boolean, timestamptz, text, uuid, text, inet, text) TO easyrmm_app;

-- Removes a change's data: its input, every run's result and its masked
-- values, so undo goes with them. The caller needs registry.edit, job.manage
-- and job.view_sensitive at every run's site, and must not be the change's
-- author. Answers not_found, forbidden, author (recorded as denied, bounded),
-- run_open, removed (nothing was left) or ok with what was removed.
-- +goose StatementBegin
CREATE FUNCTION easyrmm_registry_data_remove(
    p_job uuid,
    p_edit_all boolean, p_edit_orgs uuid[], p_edit_sites uuid[],
    p_manage_all boolean, p_manage_orgs uuid[], p_manage_sites uuid[],
    p_sens_all boolean, p_sens_orgs uuid[], p_sens_sites uuid[],
    p_at timestamptz, p_actor_type text, p_actor_id uuid, p_actor_label text,
    p_source_ip inet, p_user_agent text
) RETURNS TABLE (outcome text, out_results integer, out_result_bytes bigint, out_input_bytes integer, out_masked integer)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    j record;
    r record;
    v_first record;
    n_results integer;
    n_result_bytes bigint;
    n_input integer;
    n_masked integer;
    about jsonb;
BEGIN
    IF NOT public.easyrmm_scope_all() THEN
        RETURN QUERY SELECT 'not_found'::text, 0, 0::bigint, 0, 0;
        RETURN;
    END IF;
    SELECT jb.kind AS kind, jb.created_by AS asker INTO j FROM public.jobs jb WHERE jb.id = p_job;
    IF NOT FOUND OR j.kind <> 'registry_change' THEN
        RETURN QUERY SELECT 'not_found'::text, 0, 0::bigint, 0, 0;
        RETURN;
    END IF;
    SELECT jr.organization_id AS org, jr.site_id AS site, jr.device_id AS device INTO v_first
      FROM public.job_runs jr WHERE jr.job_id = p_job ORDER BY jr.id LIMIT 1;
    IF NOT FOUND THEN
        RETURN QUERY SELECT 'not_found'::text, 0, 0::bigint, 0, 0;
        RETURN;
    END IF;
    about := jsonb_build_object('jobId', p_job::text, 'kind', j.kind);
    FOR r IN SELECT jr.organization_id AS org, jr.site_id AS site FROM public.job_runs jr WHERE jr.job_id = p_job LOOP
        IF NOT (public.easyrmm_job_scope_covers(p_edit_all, p_edit_orgs, p_edit_sites, r.org, r.site)
                AND public.easyrmm_job_scope_covers(p_manage_all, p_manage_orgs, p_manage_sites, r.org, r.site)
                AND public.easyrmm_job_scope_covers(p_sens_all, p_sens_orgs, p_sens_sites, r.org, r.site)) THEN
            PERFORM public.easyrmm_job_refusal(p_at, p_actor_type, p_actor_id, p_actor_label, v_first.org, v_first.site,
                v_first.device, 'registry.data_remove', 'job', p_job::text, p_source_ip, p_user_agent, about);
            RETURN QUERY SELECT 'forbidden'::text, 0, 0::bigint, 0, 0;
            RETURN;
        END IF;
    END LOOP;
    IF j.asker IS NOT DISTINCT FROM p_actor_id THEN
        PERFORM public.easyrmm_job_refusal(p_at, p_actor_type, p_actor_id, p_actor_label, v_first.org, v_first.site,
            v_first.device, 'registry.data_remove', 'job', p_job::text, p_source_ip, p_user_agent, about);
        RETURN QUERY SELECT 'author'::text, 0, 0::bigint, 0, 0;
        RETURN;
    END IF;
    IF EXISTS (SELECT 1 FROM public.job_runs jr WHERE jr.job_id = p_job AND jr.status IN ('queued', 'sent', 'running')) THEN
        RETURN QUERY SELECT 'run_open'::text, 0, 0::bigint, 0, 0;
        RETURN;
    END IF;
    SELECT count(*)::integer, coalesce(sum(jr.result_bytes), 0)::bigint INTO n_results, n_result_bytes
      FROM public.job_runs jr WHERE jr.job_id = p_job AND jr.result_stored_at IS NOT NULL;
    SELECT coalesce(sum(ji.input_bytes), 0)::integer INTO n_input
      FROM public.job_inputs ji WHERE ji.job_id = p_job AND ji.removed_at IS NULL;
    SELECT count(*)::integer INTO n_masked
      FROM public.registry_masked_values mv WHERE mv.job_id = p_job AND mv.removed_at IS NULL;
    IF n_results = 0 AND n_input = 0 AND n_masked = 0 THEN
        RETURN QUERY SELECT 'removed'::text, 0, 0::bigint, 0, 0;
        RETURN;
    END IF;
    UPDATE public.job_runs SET result = NULL, result_stored_at = NULL, result_removed_at = now()
     WHERE job_id = p_job AND result_stored_at IS NOT NULL;
    UPDATE public.job_inputs SET input = NULL, removed_at = now() WHERE job_id = p_job AND removed_at IS NULL;
    UPDATE public.registry_masked_values SET data = NULL, removed_at = now() WHERE job_id = p_job AND removed_at IS NULL;
    PERFORM public.easyrmm_audit_append(p_at, p_actor_type, p_actor_id, p_actor_label, v_first.org, v_first.site,
        v_first.device, 'registry.data_remove', 'job', p_job::text, 'success', p_source_ip, p_user_agent,
        about || jsonb_build_object('results', n_results, 'resultBytes', n_result_bytes, 'inputBytes', n_input, 'maskedValues', n_masked));
    RETURN QUERY SELECT 'ok'::text, n_results, n_result_bytes, n_input, n_masked;
END
$$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION easyrmm_registry_data_remove(uuid, boolean, uuid[], uuid[], boolean, uuid[], uuid[], boolean, uuid[], uuid[], timestamptz, text, uuid, text, inet, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION easyrmm_registry_data_remove(uuid, boolean, uuid[], uuid[], boolean, uuid[], uuid[], boolean, uuid[], uuid[], timestamptz, text, uuid, text, inet, text) TO easyrmm_app;

-- +goose Down
DROP FUNCTION easyrmm_registry_data_remove(uuid, boolean, uuid[], uuid[], boolean, uuid[], uuid[], boolean, uuid[], uuid[], timestamptz, text, uuid, text, inet, text);
DROP FUNCTION easyrmm_registry_reveal(uuid, boolean, uuid[], uuid[], boolean, uuid[], uuid[], boolean, timestamptz, text, uuid, text, inet, text);
DROP FUNCTION easyrmm_registry_masked_data(uuid[]);

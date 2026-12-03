-- The audit log across restores (ADR-0062). Record IDs never repeat after a
-- restore: each is the greatest of the newest ID plus one, the sequence's
-- last value plus one, and the database clock in microseconds. An identity
-- row names the cluster and table the log lives in, and the append refuses
-- when it does not match, so no record lands in a table that a restore is
-- still loading.

-- +goose Up

CREATE TABLE audit_log_identity (
    id         boolean PRIMARY KEY DEFAULT true CHECK (id),
    cluster_id text NOT NULL,
    table_oid  oid NOT NULL
);
-- Only the owner's functions read and write it.
REVOKE ALL ON audit_log_identity FROM PUBLIC, easyrmm_app;
ALTER TABLE audit_log_identity ENABLE ROW LEVEL SECURITY;
ALTER TABLE audit_log_identity FORCE ROW LEVEL SECURITY;
CREATE POLICY audit_log_identity_owner ON audit_log_identity TO easyrmm_owner USING (true) WITH CHECK (true);

INSERT INTO audit_log_identity (id, cluster_id, table_oid)
SELECT true, system_identifier::text, 'public.audit_log'::regclass::oid FROM pg_control_system();

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION easyrmm_audit_append(
    p_occurred_at timestamptz, p_actor_type text, p_actor_id uuid, p_actor_label text,
    p_organization_id uuid, p_site_id uuid, p_device_id uuid, p_action text,
    p_target_type text, p_target_id text, p_outcome text, p_source_ip inet,
    p_user_agent text, p_details jsonb
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    max_id constant bigint := 9007199254740992; -- 2^53: what JSON readers using doubles hold exactly
    prev bytea;
    entry bytea;
    newest bigint;
    seq_last bigint;
    clk bigint;
    new_id bigint;
    cluster text;
    live_table oid;
    ident public.audit_log_identity%ROWTYPE;
BEGIN
    PERFORM pg_advisory_xact_lock(4417355204181);

    -- The cluster's identifier is read once per connection: a connection
    -- never outlives its cluster. The table's OID is looked up every time,
    -- because a restore into the same cluster can happen under it.
    cluster := nullif(current_setting('easyrmm.audit_cluster', true), '');
    IF cluster IS NULL THEN
        SELECT system_identifier::text INTO cluster FROM pg_control_system();
        PERFORM set_config('easyrmm.audit_cluster', cluster, false);
    END IF;
    live_table := 'public.audit_log'::regclass::oid;
    SELECT * INTO ident FROM public.audit_log_identity;
    IF NOT FOUND OR ident.cluster_id IS DISTINCT FROM cluster OR ident.table_oid IS DISTINCT FROM live_table THEN
        RAISE EXCEPTION 'the audit log''s identity does not match this database: it was restored or is being restored'
            USING ERRCODE = 'integrity_constraint_violation',
                  HINT = 'Restart the server, or run: easyrmm-server audit restored';
    END IF;

    SELECT id, entry_hash INTO newest, prev FROM public.audit_log ORDER BY id DESC LIMIT 1;
    seq_last := pg_sequence_last_value('public.audit_log_id_seq'::regclass);
    clk := (extract(epoch FROM clock_timestamp()) * 1000000)::bigint;
    IF clk >= max_id THEN
        RAISE EXCEPTION 'the database clock is too far ahead for an audit record ID' USING ERRCODE = 'numeric_value_out_of_range';
    END IF;
    new_id := greatest(coalesce(newest, 0) + 1, coalesce(seq_last, 0) + 1, clk);
    IF new_id >= max_id THEN
        RAISE EXCEPTION 'the next audit record ID (%) is 2^53 or more', new_id USING ERRCODE = 'numeric_value_out_of_range';
    END IF;

    entry := sha256(coalesce(prev, ''::bytea) || convert_to(public.easyrmm_audit_canonical(
        p_occurred_at, p_actor_type, p_actor_id, p_actor_label, p_organization_id, p_site_id,
        p_device_id, p_action, p_target_type, p_target_id, p_outcome, p_source_ip,
        p_user_agent, p_details), 'UTF8'));
    PERFORM setval('public.audit_log_id_seq', new_id, true);
    INSERT INTO public.audit_log (id, occurred_at, actor_type, actor_id, actor_label, organization_id,
        site_id, device_id, action, target_type, target_id, outcome, source_ip, user_agent,
        details, prev_hash, entry_hash)
    OVERRIDING SYSTEM VALUE
    VALUES (new_id, p_occurred_at, p_actor_type, p_actor_id, p_actor_label, p_organization_id,
        p_site_id, p_device_id, p_action, p_target_type, p_target_id, p_outcome, p_source_ip,
        p_user_agent, p_details, prev, entry);
    RETURN new_id;
END
$$;
-- +goose StatementEnd

-- How far the newest ID leads the database clock, in microseconds, and when
-- the last audit_log.ids_ahead was written. The server's hourly check.
-- +goose StatementBegin
CREATE FUNCTION easyrmm_audit_lead() RETURNS TABLE (newest_id bigint, lead_us bigint, last_reported timestamptz)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
    SELECT greatest(coalesce(max(a.id), 0), coalesce(pg_sequence_last_value('public.audit_log_id_seq'::regclass), 0))
        INTO newest_id FROM public.audit_log a;
    lead_us := newest_id - (extract(epoch FROM clock_timestamp()) * 1000000)::bigint;
    SELECT max(a.occurred_at) INTO last_reported FROM public.audit_log a WHERE a.action = 'audit_log.ids_ahead';
    RETURN NEXT;
END
$$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION easyrmm_audit_lead() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION easyrmm_audit_lead() TO easyrmm_app;

-- Every restore in the whole log, for Verify integrity.
-- +goose StatementBegin
CREATE FUNCTION easyrmm_audit_restores() RETURNS TABLE (id bigint, occurred_at timestamptz, action text, details jsonb)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
    SELECT a.id, a.occurred_at, a.action, a.details FROM public.audit_log a
    WHERE a.action IN ('audit_log.restored', 'updater.rolled_back') ORDER BY a.id
$$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION easyrmm_audit_restores() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION easyrmm_audit_restores() TO easyrmm_app;

-- +goose Down
DROP FUNCTION IF EXISTS easyrmm_audit_restores();
DROP FUNCTION IF EXISTS easyrmm_audit_lead();
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION easyrmm_audit_append(
    p_occurred_at timestamptz, p_actor_type text, p_actor_id uuid, p_actor_label text,
    p_organization_id uuid, p_site_id uuid, p_device_id uuid, p_action text,
    p_target_type text, p_target_id text, p_outcome text, p_source_ip inet,
    p_user_agent text, p_details jsonb
) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    prev bytea;
    entry bytea;
    new_id bigint;
BEGIN
    PERFORM pg_advisory_xact_lock(4417355204181);
    SELECT entry_hash INTO prev FROM public.audit_log ORDER BY id DESC LIMIT 1;
    entry := sha256(coalesce(prev, ''::bytea) || convert_to(public.easyrmm_audit_canonical(
        p_occurred_at, p_actor_type, p_actor_id, p_actor_label, p_organization_id, p_site_id,
        p_device_id, p_action, p_target_type, p_target_id, p_outcome, p_source_ip,
        p_user_agent, p_details), 'UTF8'));
    INSERT INTO public.audit_log (occurred_at, actor_type, actor_id, actor_label, organization_id,
        site_id, device_id, action, target_type, target_id, outcome, source_ip, user_agent,
        details, prev_hash, entry_hash)
    VALUES (p_occurred_at, p_actor_type, p_actor_id, p_actor_label, p_organization_id,
        p_site_id, p_device_id, p_action, p_target_type, p_target_id, p_outcome, p_source_ip,
        p_user_agent, p_details, prev, entry)
    RETURNING id INTO new_id;
    RETURN new_id;
END
$$;
-- +goose StatementEnd
DROP TABLE IF EXISTS audit_log_identity;

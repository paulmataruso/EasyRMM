-- Logs follow the organization or site that held them to the grave
-- (ADR-0060, "Removed devices' logs stay until retention ends"): deleting an
-- organization or a site records it here, from a BEFORE DELETE trigger in the
-- deleting transaction, and a worker (logsettings.RunPurges) deletes the
-- scope's logs from the log store once the transactions that were storing
-- logs for it have ended. A device removed on its own leaves its logs until
-- retention ends.

-- +goose Up
CREATE TABLE log_purges (
    id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    scope_kind   text NOT NULL CHECK (scope_kind IN ('organization', 'site')),
    -- No foreign key: the row outlives what it names.
    scope_id     uuid NOT NULL,
    scope_label  text NOT NULL DEFAULT '',
    requested_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX log_purges_scope ON log_purges (scope_kind, scope_id);
ALTER TABLE log_purges ENABLE ROW LEVEL SECURITY;
ALTER TABLE log_purges FORCE ROW LEVEL SECURITY;
CREATE POLICY log_purges_system ON log_purges TO easyrmm_app USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
CREATE POLICY log_purges_owner ON log_purges TO easyrmm_owner USING (true) WITH CHECK (true);
GRANT SELECT, UPDATE, DELETE ON log_purges TO easyrmm_app;

-- +goose StatementBegin
CREATE FUNCTION easyrmm_record_log_purge() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
    INSERT INTO log_purges (scope_kind, scope_id, scope_label)
    VALUES (CASE TG_TABLE_NAME WHEN 'organizations' THEN 'organization' ELSE 'site' END, OLD.id, left(OLD.name, 200))
    ON CONFLICT (scope_kind, scope_id) DO NOTHING;
    RETURN OLD;
END
$$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION easyrmm_record_log_purge() FROM PUBLIC;

CREATE TRIGGER organizations_log_purge BEFORE DELETE ON organizations
    FOR EACH ROW EXECUTE FUNCTION easyrmm_record_log_purge();
CREATE TRIGGER sites_log_purge BEFORE DELETE ON sites
    FOR EACH ROW EXECUTE FUNCTION easyrmm_record_log_purge();

-- +goose Down
DROP TRIGGER sites_log_purge ON sites;
DROP TRIGGER organizations_log_purge ON organizations;
DROP FUNCTION easyrmm_record_log_purge();
DROP TABLE log_purges;

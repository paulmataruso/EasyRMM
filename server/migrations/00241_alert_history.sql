-- The alert history log (ADR-0019, amended): an alert is kept for good. It
-- used to go with its device (ON DELETE CASCADE, and a delete when the device
-- moved to another organization). Now it is detached instead: it keeps the
-- device's name, organization and site as they were, loses its device
-- reference, and is resolved if it was still open. A detached alert belongs
-- to that organization, so the device's new one never sees it, and nothing
-- that looks alerts up by device can count, notify or resolve it again.
-- Deleting the organization deletes its kept alerts with it: nothing of a
-- former client stays behind.

-- +goose Up
-- alerts forces row-level security, on its owner too.
SELECT set_config('easyrmm.scope_all', 'on', true);

-- The five kept columns are written when an alert is detached; while it has
-- its device, the device's own values are read. The record outlives a site
-- deleted later, so the site has no foreign key; it goes with its
-- organization, which can be deleted only once its devices and sites are.
ALTER TABLE alerts
    ALTER COLUMN device_id DROP NOT NULL,
    DROP CONSTRAINT alerts_device_id_fkey,
    ADD CONSTRAINT alerts_device_id_fkey FOREIGN KEY (device_id) REFERENCES devices (id) ON DELETE SET NULL,
    ADD COLUMN device_name text NOT NULL DEFAULT '',
    ADD COLUMN organization_id uuid REFERENCES organizations (id) ON DELETE CASCADE,
    ADD COLUMN organization_name text NOT NULL DEFAULT '',
    ADD COLUMN site_id uuid,
    ADD COLUMN site_name text NOT NULL DEFAULT '',
    ADD CONSTRAINT alerts_detached CHECK (device_id IS NOT NULL
        OR (organization_id IS NOT NULL AND site_id IS NOT NULL AND status = 'resolved'));

-- Only the retention purge looked alerts up by when they resolved.
DROP INDEX alerts_resolved_idx;

DROP POLICY alerts_read ON alerts;
CREATE POLICY alerts_read ON alerts FOR SELECT
    USING (easyrmm_scope_all()
        OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id)
        OR (device_id IS NULL AND (organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
            OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))));

-- +goose StatementBegin
CREATE FUNCTION easyrmm_alert_detach() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    was text := coalesce(current_setting('easyrmm.scope_all', true), '');
BEGIN
    -- Whoever removes or moves the device may not change alerts itself.
    PERFORM set_config('easyrmm.scope_all', 'on', true);
    IF OLD.quick_assist THEN
        -- A Quick Assist session's alerts were never listed.
        DELETE FROM alerts WHERE device_id = OLD.id;
    ELSE
        UPDATE alerts a SET device_id = NULL, device_name = OLD.name,
                organization_id = OLD.organization_id, organization_name = o.name,
                site_id = OLD.site_id, site_name = s.name,
                status = 'resolved', resolved_at = coalesce(a.resolved_at, now()),
                resolution = coalesce(a.resolution, 'not_covered')
            FROM organizations o, sites s
            WHERE a.device_id = OLD.id AND o.id = OLD.organization_id AND s.id = OLD.site_id;
    END IF;
    PERFORM set_config('easyrmm.scope_all', was, true);
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END
$$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION easyrmm_alert_detach() FROM PUBLIC;

CREATE TRIGGER devices_keep_alerts_delete BEFORE DELETE ON devices
    FOR EACH ROW EXECUTE FUNCTION easyrmm_alert_detach();
CREATE TRIGGER devices_keep_alerts_move BEFORE UPDATE OF organization_id ON devices
    FOR EACH ROW WHEN (OLD.organization_id IS DISTINCT FROM NEW.organization_id)
    EXECUTE FUNCTION easyrmm_alert_detach();

-- The notification journal (ADR-0053) reads an open alert's detaching as it
-- read its deletion before, so what channels are told does not change. A
-- detached alert, deleted with its organization, was told of already.
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION easyrmm_alert_journal() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    why text;
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO notification_events (subject_type, subject_id, event, new_row)
        VALUES ('alert', NEW.id, 'opened', to_jsonb(NEW));
    ELSIF TG_OP = 'UPDATE' AND NOT (OLD.device_id IS NOT NULL AND NEW.device_id IS NULL) THEN
        INSERT INTO notification_events (subject_type, subject_id, event, old_row, new_row)
        VALUES ('alert', NEW.id,
                CASE WHEN NEW.status = 'resolved' AND OLD.status <> 'resolved' THEN 'resolved'
                     WHEN NEW.status <> 'resolved' AND OLD.status = 'resolved' THEN 'reopened'
                     ELSE 'acknowledged' END,
                to_jsonb(OLD), to_jsonb(NEW));
    ELSIF TG_OP = 'DELETE' AND OLD.device_id IS NULL THEN
        NULL;
    ELSE
        why := coalesce(nullif(current_setting('easyrmm.alert_delete_reason', true), ''), 'device_removed');
        INSERT INTO notification_events (subject_type, subject_id, event, old_row, new_row)
        VALUES ('alert', OLD.id, 'deleted', to_jsonb(OLD), jsonb_build_object('reason', why));
    END IF;
    RETURN NULL;
END
$$;
-- +goose StatementEnd

-- +goose Down
SELECT set_config('easyrmm.scope_all', 'on', true);
DROP TRIGGER IF EXISTS devices_keep_alerts_move ON devices;
DROP TRIGGER IF EXISTS devices_keep_alerts_delete ON devices;
DROP FUNCTION IF EXISTS easyrmm_alert_detach();

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION easyrmm_alert_journal() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    why text;
BEGIN
    IF TG_OP = 'INSERT' THEN
        INSERT INTO notification_events (subject_type, subject_id, event, new_row)
        VALUES ('alert', NEW.id, 'opened', to_jsonb(NEW));
    ELSIF TG_OP = 'UPDATE' THEN
        INSERT INTO notification_events (subject_type, subject_id, event, old_row, new_row)
        VALUES ('alert', NEW.id,
                CASE WHEN NEW.status = 'resolved' AND OLD.status <> 'resolved' THEN 'resolved'
                     WHEN NEW.status <> 'resolved' AND OLD.status = 'resolved' THEN 'reopened'
                     ELSE 'acknowledged' END,
                to_jsonb(OLD), to_jsonb(NEW));
    ELSE
        why := coalesce(nullif(current_setting('easyrmm.alert_delete_reason', true), ''), 'device_removed');
        INSERT INTO notification_events (subject_type, subject_id, event, old_row, new_row)
        VALUES ('alert', OLD.id, 'deleted', to_jsonb(OLD), jsonb_build_object('reason', why));
    END IF;
    RETURN NULL;
END
$$;
-- +goose StatementEnd

-- The older schema cannot hold an alert without its device.
DELETE FROM alerts WHERE device_id IS NULL;
DROP POLICY alerts_read ON alerts;
CREATE POLICY alerts_read ON alerts FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
ALTER TABLE alerts
    DROP CONSTRAINT alerts_detached,
    DROP COLUMN device_name,
    DROP COLUMN organization_id,
    DROP COLUMN organization_name,
    DROP COLUMN site_id,
    DROP COLUMN site_name,
    ALTER COLUMN device_id SET NOT NULL,
    DROP CONSTRAINT alerts_device_id_fkey,
    ADD CONSTRAINT alerts_device_id_fkey FOREIGN KEY (device_id) REFERENCES devices (id) ON DELETE CASCADE;
CREATE INDEX alerts_resolved_idx ON alerts (resolved_at) WHERE status = 'resolved';

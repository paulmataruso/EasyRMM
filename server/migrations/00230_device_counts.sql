-- Monthly device counts for billing (ADR-0122). One row for each device an
-- organization had in a month, written while the month runs and left alone
-- afterwards, so that removing a device later changes nothing. No row has a
-- foreign key: the facts outlive the device, the site and the organization.

-- +goose Up
CREATE TABLE device_months (
    month              date NOT NULL CHECK (extract(day FROM month) = 1),
    organization_id    uuid NOT NULL,
    device_id          uuid NOT NULL,
    site_id            uuid NOT NULL,
    organization_name  text NOT NULL,
    site_name          text NOT NULL,
    platform           text NOT NULL,
    role               text,
    agent_role         text,
    os_description     text NOT NULL,
    checked_in         boolean NOT NULL,
    PRIMARY KEY (month, organization_id, device_id)
);
CREATE INDEX device_months_device_idx ON device_months (device_id, month);

ALTER TABLE device_months ENABLE ROW LEVEL SECURITY;
ALTER TABLE device_months FORCE ROW LEVEL SECURITY;
CREATE POLICY device_months_read ON device_months FOR SELECT
    USING (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    );
CREATE POLICY device_months_write ON device_months FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());

-- The months that were recorded, and since when. A month without a row here
-- was not recorded: its report says so and gives no counts.
CREATE TABLE device_count_months (
    month          date PRIMARY KEY CHECK (extract(day FROM month) = 1),
    recorded_from  timestamptz NOT NULL
);
ALTER TABLE device_count_months ENABLE ROW LEVEL SECURITY;
ALTER TABLE device_count_months FORCE ROW LEVEL SECURITY;
CREATE POLICY device_count_months_read ON device_count_months FOR SELECT USING (true);
CREATE POLICY device_count_months_write ON device_count_months FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());

GRANT SELECT, INSERT, UPDATE, DELETE ON device_months, device_count_months TO easyrmm_app;

-- Records device d in the calendar month (UTC) of p_at. Only enrolled devices
-- count: not Quick Assist's temporary ones, and not a record a newer
-- enrollment of the same computer replaced. It runs for whoever changed the
-- device, whose data scope need not cover the row, so it widens the scope for
-- its own two statements' length.
-- +goose StatementBegin
CREATE FUNCTION easyrmm_record_device_month(d devices, p_at timestamptz) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    m      date := date_trunc('month', p_at AT TIME ZONE 'UTC')::date;
    before text := coalesce(current_setting('easyrmm.scope_all', true), '');
BEGIN
    IF d.enrolled_at IS NULL OR d.quick_assist OR d.replaced_at IS NOT NULL THEN
        RETURN;
    END IF;
    PERFORM set_config('easyrmm.scope_all', 'on', true);
    INSERT INTO device_months AS r (month, organization_id, device_id, site_id, organization_name, site_name,
        platform, role, agent_role, os_description, checked_in)
    SELECT m, d.organization_id, d.id, d.site_id, o.name, s.name, d.platform, d.role, d.agent_role, d.os_description,
        coalesce(date_trunc('month', d.agent_last_seen_at AT TIME ZONE 'UTC')::date = m, false)
    FROM organizations o JOIN sites s ON s.organization_id = o.id
    WHERE o.id = d.organization_id AND s.id = d.site_id
    ON CONFLICT (month, organization_id, device_id) DO UPDATE SET
        site_id = EXCLUDED.site_id, organization_name = EXCLUDED.organization_name, site_name = EXCLUDED.site_name,
        platform = EXCLUDED.platform, role = EXCLUDED.role, agent_role = EXCLUDED.agent_role,
        os_description = EXCLUDED.os_description, checked_in = r.checked_in OR EXCLUDED.checked_in
    WHERE (r.site_id, r.organization_name, r.site_name, r.platform, r.role, r.agent_role, r.os_description, r.checked_in)
        IS DISTINCT FROM (EXCLUDED.site_id, EXCLUDED.organization_name, EXCLUDED.site_name, EXCLUDED.platform,
            EXCLUDED.role, EXCLUDED.agent_role, EXCLUDED.os_description, r.checked_in OR EXCLUDED.checked_in);
    PERFORM set_config('easyrmm.scope_all', before, true);
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE FUNCTION easyrmm_count_device() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    before text;
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM easyrmm_record_device_month(NEW, NEW.enrolled_at);
    ELSIF TG_OP = 'DELETE' THEN
        PERFORM easyrmm_record_device_month(OLD, now());
    ELSIF (NEW.quick_assist AND NOT OLD.quick_assist) OR (NEW.replaced_at IS NOT NULL AND OLD.replaced_at IS NULL) THEN
        -- It turns out not to be a device of its own: this month forgets it.
        before := coalesce(current_setting('easyrmm.scope_all', true), '');
        PERFORM set_config('easyrmm.scope_all', 'on', true);
        DELETE FROM device_months
            WHERE device_id = NEW.id AND month = date_trunc('month', now() AT TIME ZONE 'UTC')::date;
        PERFORM set_config('easyrmm.scope_all', before, true);
    ELSE
        -- A device that moves organization counts this month only in the one
        -- it ends the month in: the old one's row of this month goes, and the
        -- months before stay as they were.
        IF NEW.organization_id <> OLD.organization_id THEN
            before := coalesce(current_setting('easyrmm.scope_all', true), '');
            PERFORM set_config('easyrmm.scope_all', 'on', true);
            DELETE FROM device_months
                WHERE device_id = NEW.id AND organization_id = OLD.organization_id
                AND month = date_trunc('month', now() AT TIME ZONE 'UTC')::date;
            PERFORM set_config('easyrmm.scope_all', before, true);
        END IF;
        PERFORM easyrmm_record_device_month(NEW, coalesce(
            CASE WHEN NEW.agent_last_seen_at IS DISTINCT FROM OLD.agent_last_seen_at THEN NEW.agent_last_seen_at END,
            now()));
    END IF;
    RETURN NULL;
END
$$;
-- +goose StatementEnd

CREATE TRIGGER devices_count_insert AFTER INSERT ON devices
    FOR EACH ROW WHEN (NEW.enrolled_at IS NOT NULL)
    EXECUTE FUNCTION easyrmm_count_device();
CREATE TRIGGER devices_count_delete AFTER DELETE ON devices
    FOR EACH ROW WHEN (OLD.enrolled_at IS NOT NULL)
    EXECUTE FUNCTION easyrmm_count_device();
-- Most updates are heartbeats that change nothing counted: only the first
-- check-in of a month passes.
CREATE TRIGGER devices_count_update AFTER UPDATE ON devices
    FOR EACH ROW WHEN (NEW.enrolled_at IS NOT NULL AND (
        OLD.enrolled_at IS DISTINCT FROM NEW.enrolled_at
        OR OLD.organization_id IS DISTINCT FROM NEW.organization_id
        OR OLD.site_id IS DISTINCT FROM NEW.site_id
        OR OLD.platform IS DISTINCT FROM NEW.platform
        OR OLD.role IS DISTINCT FROM NEW.role
        OR OLD.agent_role IS DISTINCT FROM NEW.agent_role
        OR OLD.os_description IS DISTINCT FROM NEW.os_description
        OR OLD.quick_assist IS DISTINCT FROM NEW.quick_assist
        OR OLD.replaced_at IS DISTINCT FROM NEW.replaced_at
        OR date_trunc('month', OLD.agent_last_seen_at AT TIME ZONE 'UTC')
            IS DISTINCT FROM date_trunc('month', NEW.agent_last_seen_at AT TIME ZONE 'UTC')))
    EXECUTE FUNCTION easyrmm_count_device();

-- +goose Down
DROP TRIGGER devices_count_update ON devices;
DROP TRIGGER devices_count_delete ON devices;
DROP TRIGGER devices_count_insert ON devices;
DROP FUNCTION easyrmm_count_device();
DROP FUNCTION easyrmm_record_device_month(devices, timestamptz);
DROP TABLE device_count_months;
DROP TABLE device_months;

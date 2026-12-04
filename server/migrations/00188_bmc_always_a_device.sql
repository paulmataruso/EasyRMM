-- A controller always belongs to a device (ADR-0098, decided in review): one that
-- stood alone becomes a server record without an agent in its site, named after
-- the controller's host name, so alerts, row security, notifications and reports
-- need nothing of their own. Removing the device removes its controller entry;
-- the account stays among the credentials.

-- +goose Up

SELECT set_config('easyrmm.scope_all', 'on', true);

-- +goose StatementBegin
DO $$
DECLARE
    b record;
    d uuid;
BEGIN
    FOR b IN SELECT id, organization_id, site_id, address FROM bmcs WHERE device_id IS NULL LOOP
        INSERT INTO devices (organization_id, site_id, name, hostname, platform, role)
        VALUES (b.organization_id, b.site_id,
                left(btrim(regexp_replace(regexp_replace(b.address, ':[0-9]+$', ''), '^\[|\]$', '', 'g')), 255),
                left(btrim(regexp_replace(regexp_replace(b.address, ':[0-9]+$', ''), '^\[|\]$', '', 'g')), 255),
                'other', 'server')
        RETURNING id INTO d;
        UPDATE bmcs SET device_id = d WHERE id = b.id;
    END LOOP;
END $$;
-- +goose StatementEnd

ALTER TABLE bmcs DROP CONSTRAINT bmcs_device_id_fkey;
ALTER TABLE bmcs ALTER COLUMN device_id SET NOT NULL;
ALTER TABLE bmcs ADD CONSTRAINT bmcs_device_id_fkey FOREIGN KEY (device_id) REFERENCES devices (id) ON DELETE CASCADE;

-- +goose Down
ALTER TABLE bmcs DROP CONSTRAINT bmcs_device_id_fkey;
ALTER TABLE bmcs ALTER COLUMN device_id DROP NOT NULL;
ALTER TABLE bmcs ADD CONSTRAINT bmcs_device_id_fkey FOREIGN KEY (device_id) REFERENCES devices (id) ON DELETE SET NULL;

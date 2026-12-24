-- Files kept with a device (ADR-0066): a device is a fifth subject of an
-- attachment, beside the organization, a site, an asset and a page. They are
-- scoped, counted against the quota and trashed like the others, so the
-- policies and the uncounting trigger of 00152 and 00156 cover them unchanged.

-- +goose Up

-- A device's file names the device's own organization and site. It goes with
-- the device when the device is removed, as the device's pages do.
ALTER TABLE doc_attachments ADD COLUMN device_id uuid REFERENCES devices (id) ON DELETE CASCADE;
ALTER TABLE doc_attachments DROP CONSTRAINT doc_attachments_check1;
ALTER TABLE doc_attachments ADD CONSTRAINT doc_attachments_one_subject CHECK (num_nonnulls(asset_id, page_id, device_id) <= 1);
ALTER TABLE doc_attachments ADD CONSTRAINT doc_attachments_device_site CHECK (device_id IS NULL OR site_id IS NOT NULL);
CREATE INDEX doc_attachments_device_idx ON doc_attachments (device_id, uploaded_at DESC) WHERE device_id IS NOT NULL;

-- +goose StatementBegin
CREATE FUNCTION doc_attachments_check_device() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.device_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM devices d WHERE d.id = NEW.device_id AND d.organization_id = NEW.organization_id
            AND d.site_id = NEW.site_id) THEN
        RAISE EXCEPTION 'a device''s file belongs to the device''s organization and site' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END
$$;
-- +goose StatementEnd
CREATE TRIGGER doc_attachments_check_device BEFORE INSERT OR UPDATE OF device_id, organization_id, site_id ON doc_attachments
    FOR EACH ROW EXECUTE FUNCTION doc_attachments_check_device();

-- +goose Down
DROP TRIGGER doc_attachments_check_device ON doc_attachments;
DROP FUNCTION doc_attachments_check_device();
DROP INDEX doc_attachments_device_idx;
ALTER TABLE doc_attachments DROP CONSTRAINT doc_attachments_device_site;
ALTER TABLE doc_attachments DROP CONSTRAINT doc_attachments_one_subject;
ALTER TABLE doc_attachments DROP COLUMN device_id;
ALTER TABLE doc_attachments ADD CONSTRAINT doc_attachments_check1 CHECK (num_nonnulls(asset_id, page_id) <= 1);

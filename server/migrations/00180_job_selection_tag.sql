-- +goose Up
-- A job's selection can be the devices of an organization that carry a tag (ADR-0064, Targets).
ALTER TABLE job_selections DROP CONSTRAINT job_selections_kind_check;
ALTER TABLE job_selections ADD CONSTRAINT job_selections_kind_check CHECK (kind IN ('organization', 'site', 'group', 'tag'));
ALTER TABLE job_selections ADD COLUMN tag text NOT NULL DEFAULT '' CHECK (length(tag) <= 64);

-- A person who sees a device at one site (and no whole organization) reads its tags too, so a tag selection counts
-- the devices they can see. Changing tags stays with the organization's scope.
CREATE POLICY device_tags_site_read ON device_tags FOR SELECT
    USING (EXISTS (SELECT 1 FROM devices d WHERE d.id = device_tags.device_id));

-- +goose Down
DROP POLICY device_tags_site_read ON device_tags;
ALTER TABLE job_selections DROP COLUMN tag;
ALTER TABLE job_selections DROP CONSTRAINT job_selections_kind_check;
ALTER TABLE job_selections ADD CONSTRAINT job_selections_kind_check CHECK (kind IN ('organization', 'site', 'group'));

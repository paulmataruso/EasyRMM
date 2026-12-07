-- Microsoft Office in the software catalog (ADR-0105 D9): a catalog entry whose
-- source is 'office' keeps a saved Office choice (products, channel, edition,
-- languages, excluded apps, activation) in office_config, so a policy can
-- install Office by scope with the same job path. The identifier is the short
-- name the operator gives; the table stays unique on (organization, source,
-- identifier). The file columns stay NULL, as for the package-manager sources.

-- +goose Up
ALTER TABLE software_catalog DROP CONSTRAINT software_catalog_source_check;
ALTER TABLE software_catalog ADD CONSTRAINT software_catalog_source_check
    CHECK (source IN ('winget', 'choco', 'apt', 'dnf', 'private', 'office'));

ALTER TABLE software_catalog ADD COLUMN office_config jsonb;

ALTER TABLE software_catalog ADD CONSTRAINT software_catalog_office_config CHECK (
    (source = 'office' AND office_config IS NOT NULL AND jsonb_typeof(office_config) = 'object')
    OR
    (source <> 'office' AND office_config IS NULL)
);

-- +goose Down
ALTER TABLE software_catalog DROP CONSTRAINT software_catalog_office_config;
DELETE FROM software_catalog WHERE source = 'office';
ALTER TABLE software_catalog DROP COLUMN office_config;
ALTER TABLE software_catalog DROP CONSTRAINT software_catalog_source_check;
ALTER TABLE software_catalog ADD CONSTRAINT software_catalog_source_check
    CHECK (source IN ('winget', 'choco', 'apt', 'dnf', 'private'));

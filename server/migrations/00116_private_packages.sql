-- Private software packages (ADR-0092): a catalog entry whose source is
-- 'private' names an installer file an operator uploaded to the server. The
-- file itself lives on disk under the server's packages directory; file_path is
-- relative to it. No new table: private is one more source of the catalog.

-- +goose Up
ALTER TABLE software_catalog DROP CONSTRAINT software_catalog_source_check;
ALTER TABLE software_catalog ADD CONSTRAINT software_catalog_source_check
    CHECK (source IN ('winget', 'choco', 'apt', 'dnf', 'private'));

ALTER TABLE software_catalog
    ADD COLUMN file_path      text,
    ADD COLUMN file_size      bigint,
    ADD COLUMN sha256         text,
    ADD COLUMN installer_type text;

ALTER TABLE software_catalog ADD CONSTRAINT software_catalog_private_file CHECK (
    (source = 'private'
        AND file_path IS NOT NULL AND length(file_path) BETWEEN 1 AND 512
        AND file_size IS NOT NULL AND file_size BETWEEN 1 AND 524288000
        AND sha256 IS NOT NULL AND sha256 ~ '^[0-9a-f]{64}$'
        AND installer_type IN ('msi', 'exe', 'deb', 'rpm'))
    OR
    (source <> 'private'
        AND file_path IS NULL AND file_size IS NULL AND sha256 IS NULL AND installer_type IS NULL)
);

-- +goose Down
ALTER TABLE software_catalog DROP CONSTRAINT software_catalog_private_file;
DELETE FROM software_catalog WHERE source = 'private';
ALTER TABLE software_catalog DROP COLUMN file_path, DROP COLUMN file_size, DROP COLUMN sha256, DROP COLUMN installer_type;
ALTER TABLE software_catalog DROP CONSTRAINT software_catalog_source_check;
ALTER TABLE software_catalog ADD CONSTRAINT software_catalog_source_check
    CHECK (source IN ('winget', 'choco', 'apt', 'dnf'));

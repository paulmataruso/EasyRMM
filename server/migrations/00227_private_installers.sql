-- Private software installers, completed (ADR-0119): .msix, the installer's
-- arguments, an .exe's uninstall command, a device-side detection rule and the
-- Authenticode signer the upload named. uninstall_command stays the
-- technicians' note it was (ADR-0028); uninstall_run is what is run.

-- +goose Up
ALTER TABLE software_catalog
    ADD COLUMN install_args  text NOT NULL DEFAULT '' CHECK (length(install_args) <= 1000),
    ADD COLUMN uninstall_run text NOT NULL DEFAULT '' CHECK (length(uninstall_run) <= 1000),
    ADD COLUMN detect_kind   text NOT NULL DEFAULT '' CHECK (detect_kind IN ('', 'file', 'registry', 'msix')),
    ADD COLUMN detect_value  text NOT NULL DEFAULT '' CHECK (length(detect_value) <= 500),
    ADD COLUMN signer_state  text NOT NULL DEFAULT '' CHECK (signer_state IN ('', 'signed', 'signer_read', 'unsigned', 'invalid', 'unknown')),
    ADD COLUMN signer_name   text NOT NULL DEFAULT '' CHECK (length(signer_name) <= 300);

ALTER TABLE software_catalog DROP CONSTRAINT software_catalog_private_file;
ALTER TABLE software_catalog ADD CONSTRAINT software_catalog_private_file CHECK (
    (source = 'private'
        AND file_path IS NOT NULL AND length(file_path) BETWEEN 1 AND 512
        AND file_size IS NOT NULL AND file_size BETWEEN 1 AND 524288000
        AND sha256 IS NOT NULL AND sha256 ~ '^[0-9a-f]{64}$'
        AND installer_type IN ('msi', 'msix', 'exe', 'deb', 'rpm'))
    OR
    (source <> 'private'
        AND file_path IS NULL AND file_size IS NULL AND sha256 IS NULL AND installer_type IS NULL
        AND install_args = '' AND uninstall_run = '' AND detect_kind = '' AND detect_value = '' AND signer_state = '' AND signer_name = '')
);
-- A stored file is shared by every row of its hash; deleting looks them up.
CREATE INDEX software_catalog_file_path_idx ON software_catalog (file_path) WHERE file_path IS NOT NULL;

-- +goose Down
DROP INDEX software_catalog_file_path_idx;
ALTER TABLE software_catalog DROP CONSTRAINT software_catalog_private_file;
DELETE FROM software_catalog WHERE installer_type = 'msix';
ALTER TABLE software_catalog DROP COLUMN install_args, DROP COLUMN uninstall_run, DROP COLUMN detect_kind,
    DROP COLUMN detect_value, DROP COLUMN signer_state, DROP COLUMN signer_name;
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

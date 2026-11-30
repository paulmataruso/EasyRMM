-- Software catalog (ADR-0028): the packages an organization manages. An entry
-- names a package in a package manager; policies (the next migration) say where
-- it is installed, kept up to date or removed. install_command and
-- uninstall_command are reference notes for technicians: jobs never run them,
-- they run EasyRMM's own per-manager scripts with the identifier as an argument.

-- +goose Up
CREATE TABLE software_catalog (
    id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id    uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    name               text NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 200),
    identifier         text NOT NULL CHECK (length(identifier) BETWEEN 1 AND 128),
    source             text NOT NULL CHECK (source IN ('winget', 'choco', 'apt', 'dnf')),
    -- Empty takes the newest; otherwise the version installs are pinned to.
    version_constraint text NOT NULL DEFAULT '' CHECK (length(version_constraint) <= 64),
    install_command    text NOT NULL DEFAULT '' CHECK (length(install_command) <= 1000),
    uninstall_command  text NOT NULL DEFAULT '' CHECK (length(uninstall_command) <= 1000),
    notes              text NOT NULL DEFAULT '' CHECK (length(notes) <= 4000),
    enabled            boolean NOT NULL DEFAULT true,
    created_by         uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at         timestamptz NOT NULL DEFAULT now(),
    updated_at         timestamptz NOT NULL DEFAULT now(),
    UNIQUE (organization_id, id)
);
CREATE UNIQUE INDEX software_catalog_org_package_key ON software_catalog (organization_id, source, lower(identifier));
CREATE TRIGGER software_catalog_touch BEFORE UPDATE ON software_catalog
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

ALTER TABLE software_catalog ENABLE ROW LEVEL SECURITY;
ALTER TABLE software_catalog FORCE ROW LEVEL SECURITY;
CREATE POLICY software_catalog_tenant ON software_catalog
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')));
GRANT SELECT, INSERT, UPDATE, DELETE ON software_catalog TO easyrmm_app;

-- +goose Down
DROP TABLE software_catalog;

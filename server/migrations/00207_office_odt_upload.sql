-- The offline Office Deployment Tool (WP-O6, ADR-0105 D4): a private package that
-- is an .exe may be flagged as the organization's Office Deployment Tool. An
-- Office job hands it to a computer that cannot get Microsoft's download; the
-- computer still checks its Authenticode signature. One per organization: the
-- job has to pick one without asking.

-- +goose Up
ALTER TABLE software_catalog ADD COLUMN office_odt boolean NOT NULL DEFAULT false;

ALTER TABLE software_catalog ADD CONSTRAINT software_catalog_office_odt CHECK (
    NOT office_odt OR (source = 'private' AND installer_type = 'exe')
);

CREATE UNIQUE INDEX software_catalog_one_odt ON software_catalog (organization_id) WHERE office_odt;

-- +goose Down
DROP INDEX software_catalog_one_odt;
ALTER TABLE software_catalog DROP CONSTRAINT software_catalog_office_odt;
ALTER TABLE software_catalog DROP COLUMN office_odt;

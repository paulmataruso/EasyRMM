-- Notices at 80% and 100% of an organization's documentation quota and of the
-- deployment's storage limit (ADR-0066, "Storage"; ADR-0053's sender): one
-- row for each level reached, so that a level is told once and is told again
-- only after usage has fallen below it and come back.

-- +goose Up

CREATE TABLE doc_quota_notices (
    -- Null for the deployment's limit.
    organization_id uuid REFERENCES organizations (id) ON DELETE CASCADE,
    level           smallint NOT NULL CHECK (level IN (80, 100)),
    sent_at         timestamptz NOT NULL DEFAULT now(),
    UNIQUE NULLS NOT DISTINCT (organization_id, level)
);

-- Written by the server for the system only: the console reads usage through
-- doc_storage_usage, not this.
ALTER TABLE doc_quota_notices ENABLE ROW LEVEL SECURITY;
ALTER TABLE doc_quota_notices FORCE ROW LEVEL SECURITY;
CREATE POLICY doc_quota_notices_system ON doc_quota_notices USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, DELETE ON doc_quota_notices TO easyrmm_app;

-- +goose Down
DROP TABLE doc_quota_notices;

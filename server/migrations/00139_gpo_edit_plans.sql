-- Group Policy edits made through a backup and an import (ADR-0083 section 4): the plan the server built for one change, kept until it
-- runs. The zip holds the files that change; the controller receives it in pieces and the job refuses a zip whose hash is not the one
-- kept here, so an approval is for exactly this change. Written with the system scope only; the service checks gpo.manage first.

-- +goose Up
CREATE TABLE gpo_edit_plans (
    id              uuid PRIMARY KEY,
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id         uuid NOT NULL REFERENCES sites (id) ON DELETE CASCADE,
    device_id       uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    gpo_id          uuid NOT NULL,
    area            text NOT NULL CHECK (area IN ('security', 'audit', 'scripts', 'firewall', 'preferences')),
    summary         text NOT NULL CHECK (length(summary) BETWEEN 1 AND 2000),
    diff            jsonb NOT NULL,
    sha256          text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    size_bytes      integer NOT NULL CHECK (size_bytes BETWEEN 1 AND 1048576),
    parts           integer NOT NULL CHECK (parts BETWEEN 1 AND 6),
    zip             bytea NOT NULL,
    created_by      uuid,
    created_at      timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX gpo_edit_plans_org_idx ON gpo_edit_plans (organization_id, created_at DESC);
ALTER TABLE gpo_edit_plans ENABLE ROW LEVEL SECURITY;
ALTER TABLE gpo_edit_plans FORCE ROW LEVEL SECURITY;
CREATE POLICY gpo_edit_plans_system ON gpo_edit_plans FOR ALL USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
-- The job's gate checks the plan a request names under the caller's scope.
CREATE POLICY gpo_edit_plans_read ON gpo_edit_plans FOR SELECT
    USING (organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')) OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')));
GRANT SELECT, INSERT, DELETE ON gpo_edit_plans TO easyrmm_app;

-- +goose Down
DROP TABLE gpo_edit_plans;

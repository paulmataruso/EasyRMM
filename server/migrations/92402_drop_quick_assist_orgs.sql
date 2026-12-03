-- Quick Assist keeps one MeshCentral group per organization through its Quick
-- Assist site (ADR-0080, amended): the table that was to hold a second,
-- separate group id was never used.

-- +goose Up
DROP TABLE IF EXISTS quick_assist_orgs;

-- +goose Down
CREATE TABLE quick_assist_orgs (
    organization_id uuid PRIMARY KEY REFERENCES organizations (id) ON DELETE CASCADE,
    mesh_id         text
);
ALTER TABLE quick_assist_orgs ENABLE ROW LEVEL SECURITY;
ALTER TABLE quick_assist_orgs FORCE ROW LEVEL SECURITY;
CREATE POLICY quick_assist_orgs_tenant ON quick_assist_orgs
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')));
GRANT SELECT, INSERT, UPDATE, DELETE ON quick_assist_orgs TO easyrmm_app;

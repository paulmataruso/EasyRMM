-- Second-person approval of a credential export (ADR-0081, offboarding: "behind
-- step-up, audit and approval"). Where an organization has the two-person
-- rule on (keystore_org_settings.two_person), an export needs a request that
-- another administrator approved; the approval is used up by the export that
-- follows it.

-- +goose Up

CREATE TABLE credential_export_requests (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    requested_by    uuid NOT NULL,
    requested_label text NOT NULL DEFAULT '',
    reason          text NOT NULL CHECK (length(reason) BETWEEN 1 AND 200),
    state           text NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'approved', 'denied', 'used')),
    decided_by      uuid,
    decided_label   text NOT NULL DEFAULT '',
    decided_at      timestamptz,
    created_at      timestamptz NOT NULL DEFAULT now(),
    expires_at      timestamptz NOT NULL,
    CHECK (decided_by IS NULL OR decided_by <> requested_by)
);
CREATE INDEX credential_export_requests_org_idx ON credential_export_requests (organization_id, created_at DESC);

ALTER TABLE credential_export_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE credential_export_requests FORCE ROW LEVEL SECURITY;
CREATE POLICY credential_export_requests_tenant ON credential_export_requests
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')));

GRANT SELECT, INSERT, UPDATE ON credential_export_requests TO easyrmm_app;

-- +goose Down

DROP TABLE credential_export_requests;

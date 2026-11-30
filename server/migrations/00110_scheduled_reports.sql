-- Scheduled reports: a report that runs on a schedule and is mailed. It runs
-- as the user who saved it (their permissions are re-checked at each run), in
-- the zone of its site or organization. next_run_at is moved under a row lock
-- when a run is claimed, so that two servers never send one occurrence twice.

-- +goose Up
CREATE TABLE scheduled_reports (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id         uuid,
    name            text NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 200),
    report_name     text NOT NULL CHECK (length(report_name) BETWEEN 1 AND 40),
    -- The report's filters (the console's query string, as an object).
    params          jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(params) = 'object'),
    schedule        jsonb NOT NULL CHECK (jsonb_typeof(schedule) = 'object'),
    timezone        text NOT NULL CHECK (length(timezone) BETWEEN 1 AND 64),
    recipients      text[] NOT NULL CHECK (cardinality(recipients) BETWEEN 1 AND 20),
    format          text NOT NULL DEFAULT 'csv' CHECK (format IN ('csv', 'html')),
    enabled         boolean NOT NULL DEFAULT true,
    created_by      uuid NOT NULL REFERENCES users (id) ON DELETE RESTRICT,
    -- The next occurrence to run; null while disabled or when none is left.
    next_run_at     timestamptz,
    last_run_at     timestamptz,
    last_status     text CHECK (last_status IN ('sent', 'failed')),
    last_detail     text NOT NULL DEFAULT '' CHECK (length(last_detail) <= 2000),
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE
);
CREATE INDEX scheduled_reports_due_idx ON scheduled_reports (next_run_at) WHERE enabled;
CREATE INDEX scheduled_reports_org_idx ON scheduled_reports (organization_id);
CREATE INDEX scheduled_reports_site_idx ON scheduled_reports (site_id) WHERE site_id IS NOT NULL;
CREATE TRIGGER scheduled_reports_touch BEFORE UPDATE ON scheduled_reports
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

ALTER TABLE scheduled_reports ENABLE ROW LEVEL SECURITY;
ALTER TABLE scheduled_reports FORCE ROW LEVEL SECURITY;
CREATE POLICY scheduled_reports_tenant ON scheduled_reports
    USING (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    );
GRANT SELECT, INSERT, UPDATE, DELETE ON scheduled_reports TO easyrmm_app;

-- +goose Down
DROP TABLE scheduled_reports;

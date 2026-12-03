-- The alert for a device that stays without its EasyPatch agent (ADR-0096).
-- It belongs to no policy, like Repair failed; the server opens and resolves
-- it. patching_agent_gaps remembers since when a device has lacked its
-- linked agent, for the grace period; a row goes when the gap does.

-- +goose Up
CREATE TABLE patching_agent_gaps (
    device_id uuid PRIMARY KEY REFERENCES devices (id) ON DELETE CASCADE,
    since     timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE patching_agent_gaps ENABLE ROW LEVEL SECURITY;
ALTER TABLE patching_agent_gaps FORCE ROW LEVEL SECURITY;
CREATE POLICY patching_agent_gaps_all ON patching_agent_gaps FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON patching_agent_gaps TO easyrmm_app;

-- At most one unresolved alert for a device.
CREATE UNIQUE INDEX alerts_patching_agent_missing_key ON alerts (device_id, subject)
    WHERE kind = 'patching_agent_missing' AND status <> 'resolved';

-- +goose Down
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM alerts WHERE kind = 'patching_agent_missing';
DROP INDEX alerts_patching_agent_missing_key;
DROP TABLE patching_agent_gaps;

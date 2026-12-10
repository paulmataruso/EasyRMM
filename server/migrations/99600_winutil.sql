-- WinUtil items on a Windows computer (ADR-0107): a native job kind, winutil, whose payload names the catalog tag and the item keys,
-- and what the last run left of each item: its state (read back by the runner), whether EasyRMM applied it, and the computer's own
-- values from before the apply, which an undo puts back. The integrator renumbers this file and merges the kind list below with
-- the other branches'.

-- +goose Up
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs DROP CONSTRAINT jobs_native_kind;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change', 'software_search', 'winutil')),
    ADD CONSTRAINT jobs_native_kind CHECK ((kind IN ('linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change', 'winutil')) = (native IS NOT NULL));

CREATE TABLE device_winutil_items (
    device_id       uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    item_key        text NOT NULL CHECK (char_length(item_key) BETWEEN 1 AND 160),
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    -- What the runner read back: on (as the item sets it), off, mixed (some parts), unknown (nothing to read), failed (the last
    -- step failed; message says why).
    state           text NOT NULL CHECK (state IN ('on', 'off', 'mixed', 'unknown', 'failed')),
    -- The setting of a combo item (a DNS provider, a multiplane overlay mode); empty for the others.
    choice          text NOT NULL DEFAULT '' CHECK (char_length(choice) <= 64),
    -- EasyRMM applied the item and has not undone it since.
    applied         boolean NOT NULL DEFAULT false,
    -- What the computer held before the apply (registry values, service start types), for the undo. Only the apply that found
    -- the item not applied writes it, so a second apply cannot overwrite the original with what the first one set.
    saved           jsonb,
    -- The last thing done: check, apply or undo, the catalog tag it used, and its message when it failed.
    last_action     text NOT NULL CHECK (last_action IN ('check', 'apply', 'undo')),
    catalog_tag     text NOT NULL CHECK (char_length(catalog_tag) <= 32),
    message         text NOT NULL DEFAULT '' CHECK (char_length(message) <= 1000),
    job_id          uuid,
    updated_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (device_id, item_key),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE
);
CREATE INDEX device_winutil_items_org_idx ON device_winutil_items (organization_id, site_id);

-- Rows are seen by the organization or site they belong to.
ALTER TABLE device_winutil_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE device_winutil_items FORCE ROW LEVEL SECURITY;
CREATE POLICY device_winutil_items_tenant ON device_winutil_items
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
GRANT SELECT, INSERT, UPDATE, DELETE ON device_winutil_items TO easyrmm_app;

-- +goose Down
DROP TABLE IF EXISTS device_winutil_items;
-- The tables force row level security; the delete must see every organization's rows.
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM jobs WHERE kind = 'winutil';
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs DROP CONSTRAINT jobs_native_kind;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change', 'software_search')),
    ADD CONSTRAINT jobs_native_kind CHECK ((kind IN ('linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change')) = (native IS NOT NULL));

-- Get help (ADR-0121): a support request from the person at a computer, with
-- optional screenshots. The settings belong to an organization and, as an
-- override, to a site. A request keeps the organization and site it was made
-- in. Like the agent-protection settings every table forces row-level
-- security, readers see their own organizations and sites, and the server
-- writes with the system scope.

-- +goose Up
CREATE TABLE help_settings (
    organization_id uuid PRIMARY KEY REFERENCES organizations (id) ON DELETE CASCADE,
    enabled         boolean NOT NULL DEFAULT false,
    label           text NOT NULL DEFAULT '' CHECK (char_length(label) <= 30),
    include_servers boolean NOT NULL DEFAULT false,
    screenshot_days integer NOT NULL DEFAULT 30 CHECK (screenshot_days BETWEEN 1 AND 365),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    updated_by      uuid REFERENCES users (id) ON DELETE SET NULL
);

CREATE TABLE help_site_settings (
    site_id         uuid PRIMARY KEY,
    organization_id uuid NOT NULL,
    mode            text NOT NULL DEFAULT 'inherit' CHECK (mode IN ('inherit', 'on', 'off')),
    label           text NOT NULL DEFAULT '' CHECK (char_length(label) <= 30),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    updated_by      uuid REFERENCES users (id) ON DELETE SET NULL,
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE
);

CREATE TABLE help_requests (
    id              uuid PRIMARY KEY,
    number          bigint GENERATED ALWAYS AS IDENTITY,
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id         uuid NOT NULL,
    site_name       text NOT NULL DEFAULT '',
    device_id       uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    device_name     text NOT NULL DEFAULT '',
    win_user        text NOT NULL CHECK (char_length(win_user) BETWEEN 1 AND 200),
    win_session     integer NOT NULL,
    body            text NOT NULL CHECK (char_length(body) BETWEEN 1 AND 2000),
    state           text NOT NULL DEFAULT 'open' CHECK (state IN ('open', 'in_progress', 'closed')),
    assignee_id     uuid REFERENCES users (id) ON DELETE SET NULL,
    assignee_name   text NOT NULL DEFAULT '',
    closing_message text NOT NULL DEFAULT '' CHECK (char_length(closing_message) <= 2000),
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    closed_at       timestamptz
);
CREATE INDEX help_requests_list ON help_requests (organization_id, state, created_at);
CREATE INDEX help_requests_device ON help_requests (device_id, created_at);

CREATE TABLE help_screenshots (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    request_id      uuid NOT NULL REFERENCES help_requests (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id         uuid NOT NULL,
    ordinal         integer NOT NULL,
    width           integer NOT NULL,
    height          integer NOT NULL,
    data            bytea NOT NULL CHECK (octet_length(data) BETWEEN 1 AND 1572864),
    created_at      timestamptz NOT NULL DEFAULT now(),
    UNIQUE (request_id, ordinal)
);
CREATE INDEX help_screenshots_age ON help_screenshots (created_at);

-- What happened to a request, and the operators' internal notes.
CREATE TABLE help_events (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    request_id      uuid NOT NULL REFERENCES help_requests (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id         uuid NOT NULL,
    at              timestamptz NOT NULL DEFAULT now(),
    actor_id        uuid,
    actor_name      text NOT NULL DEFAULT '',
    kind            text NOT NULL CHECK (kind ~ '^[a-z_]{1,40}$'),
    note            text NOT NULL DEFAULT '' CHECK (char_length(note) <= 2000)
);
CREATE INDEX help_events_request ON help_events (request_id, id);

-- A technician asking the person to Allow a remote desktop session. One
-- unanswered question a request.
CREATE TABLE help_connects (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    request_id      uuid NOT NULL REFERENCES help_requests (id) ON DELETE CASCADE,
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id         uuid NOT NULL,
    user_id         uuid NOT NULL,
    technician      text NOT NULL,
    asked_at        timestamptz NOT NULL DEFAULT now(),
    expires_at      timestamptz NOT NULL,
    answer          text CHECK (answer IN ('allow', 'refuse', 'unavailable', 'timeout')),
    answered_at     timestamptz
);
CREATE UNIQUE INDEX help_connects_open ON help_connects (request_id) WHERE answer IS NULL;
CREATE INDEX help_connects_request ON help_connects (request_id, asked_at);

-- +goose StatementBegin
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['help_settings', 'help_site_settings', 'help_requests', 'help_screenshots', 'help_events', 'help_connects'] LOOP
        EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
        EXECUTE format('ALTER TABLE %I FORCE ROW LEVEL SECURITY', t);
        EXECUTE format('CREATE POLICY %I ON %I FOR ALL USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all())', t || '_write', t);
        EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %I TO easyrmm_app', t);
    END LOOP;
    FOREACH t IN ARRAY ARRAY['help_site_settings', 'help_requests', 'help_screenshots', 'help_events', 'help_connects'] LOOP
        EXECUTE format($p$CREATE POLICY %I ON %I FOR SELECT USING (easyrmm_scope_all()
            OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
            OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))$p$, t || '_read', t);
    END LOOP;
    CREATE POLICY help_settings_read ON help_settings FOR SELECT USING (easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')));
END
$$;
-- +goose StatementEnd

-- +goose Down
SELECT set_config('easyrmm.scope_all', 'on', true);
UPDATE notices SET resolved_at = now() WHERE kind = 'help_request' AND resolved_at IS NULL;
DROP TABLE IF EXISTS help_connects, help_events, help_screenshots, help_requests, help_site_settings, help_settings;

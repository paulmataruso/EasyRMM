-- Importing from TacticalRMM (ADR-0123). An import is one run of the wizard:
-- the TRMM address (never the key), who, when, the TRMM sites chosen and the
-- version TRMM reported. Links keep what came from where, so a second run
-- matches by TRMM's IDs. Expected computers are TRMM's agents waiting for
-- EasyRMM's own agent: they are not devices, and nothing that reads devices
-- (lists, alerts, reports, device_months) reads them. A move is one install
-- call through TRMM, with TRMM's answer cut to 4 KB and the ID of the token it
-- carried (never the token).
--
-- The import itself spans organizations and is a super administrator's
-- record: only the system scope reads it. The other tables belong to an
-- organization and a site, with the usual policies; the server writes them
-- with the system scope or a super administrator's.

-- +goose Up
CREATE TABLE trmm_imports (
    id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    address          text NOT NULL CHECK (address ~ '^https://[^/?#@ ]+$' AND char_length(address) <= 300),
    -- The SHA-256 of a certificate the person pinned, lower-case hex; '' when
    -- the certificate is verified as usual.
    certificate_sha256 text NOT NULL DEFAULT '' CHECK (certificate_sha256 = '' OR certificate_sha256 ~ '^[0-9a-f]{64}$'),
    trmm_version     text NOT NULL CHECK (char_length(trmm_version) BETWEEN 1 AND 40),
    created_by       uuid REFERENCES users (id) ON DELETE SET NULL,
    created_by_label text NOT NULL DEFAULT '',
    created_at       timestamptz NOT NULL DEFAULT now(),
    -- What the key could see at Connect: {"clients": n, "sites": n, "computers": n}.
    seen             jsonb NOT NULL DEFAULT '{}',
    -- The allow-list: [{"id": n, "name": "", "clientId": n, "clientName": ""}].
    sites            jsonb NOT NULL DEFAULT '[]' CHECK (jsonb_typeof(sites) = 'array'),
    sites_chosen_at  timestamptz,
    previewed_at     timestamptz,
    imported_at      timestamptz,
    -- What the last import made and joined.
    import_counts    jsonb NOT NULL DEFAULT '{}'
);
CREATE INDEX trmm_imports_created ON trmm_imports (created_at DESC);

CREATE TABLE trmm_links (
    id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id   uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    -- The site of a site's or an agent's link; NULL for a client's.
    site_id           uuid,
    address           text NOT NULL,
    kind              text NOT NULL CHECK (kind IN ('client', 'site', 'agent')),
    trmm_id           text NOT NULL CHECK (char_length(trmm_id) BETWEEN 1 AND 64),
    -- The organization, the site or the expected computer.
    easyrmm_id        uuid NOT NULL,
    first_imported_at timestamptz NOT NULL DEFAULT now(),
    last_imported_at  timestamptz NOT NULL DEFAULT now(),
    -- Set when an import of its TRMM site no longer found it; nothing is deleted.
    gone_at           timestamptz,
    UNIQUE (address, kind, trmm_id),
    CHECK ((kind = 'client') = (site_id IS NULL)),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE
);
CREATE INDEX trmm_links_easyrmm ON trmm_links (easyrmm_id);

CREATE TABLE trmm_expected_computers (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id     uuid NOT NULL,
    site_id             uuid NOT NULL,
    import_id           uuid REFERENCES trmm_imports (id) ON DELETE SET NULL,
    address             text NOT NULL,
    trmm_agent_id       text NOT NULL CHECK (trmm_agent_id ~ '^[A-Za-z0-9]{30,64}$'),
    trmm_site_id        bigint NOT NULL,
    hostname            text NOT NULL CHECK (char_length(hostname) BETWEEN 1 AND 255),
    serial              text NOT NULL DEFAULT '' CHECK (char_length(serial) <= 200),
    monitoring_type     text NOT NULL DEFAULT '' CHECK (monitoring_type IN ('', 'server', 'workstation')),
    plat                text NOT NULL DEFAULT '' CHECK (char_length(plat) <= 40),
    goarch              text NOT NULL DEFAULT '' CHECK (char_length(goarch) <= 40),
    operating_system    text NOT NULL DEFAULT '' CHECK (char_length(operating_system) <= 300),
    trmm_status         text NOT NULL DEFAULT '' CHECK (char_length(trmm_status) <= 40),
    last_seen           timestamptz,
    -- How the last import sorted it, and why (ADR-0123, section 3).
    sort                text NOT NULL CHECK (sort IN ('can_move', 'already', 'stays', 'offline', 'needs_look')),
    reason              text NOT NULL DEFAULT '' CHECK (reason ~ '^[a-z0-9_]{0,40}$'),
    state               text NOT NULL DEFAULT 'waiting' CHECK (state IN ('waiting', 'moved', 'cannot_move', 'unreachable')),
    device_id           uuid REFERENCES devices (id) ON DELETE SET NULL,
    matched_by          text NOT NULL DEFAULT '' CHECK (matched_by IN ('', 'already', 'token', 'installer', 'person')),
    matched_at          timestamptz,
    -- A device of the same site that may be this computer, for a person to confirm.
    candidate_device_id uuid REFERENCES devices (id) ON DELETE SET NULL,
    candidate_reason    text NOT NULL DEFAULT '' CHECK (candidate_reason ~ '^[a-z0-9_]{0,40}$'),
    -- TRMM's effective patch policy approves updates; NULL until it was read.
    patched_by_trmm     boolean,
    patch_policy_read_at timestamptz,
    gone_at             timestamptz,
    first_imported_at   timestamptz NOT NULL DEFAULT now(),
    last_imported_at    timestamptz NOT NULL DEFAULT now(),
    UNIQUE (address, trmm_agent_id),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE
);
CREATE INDEX trmm_expected_computers_site ON trmm_expected_computers (site_id, hostname);
-- A device is at most one expected computer.
CREATE UNIQUE INDEX trmm_expected_computers_device ON trmm_expected_computers (device_id) WHERE device_id IS NOT NULL;

CREATE TABLE trmm_moves (
    id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    run_id               uuid NOT NULL,
    import_id            uuid NOT NULL REFERENCES trmm_imports (id) ON DELETE CASCADE,
    organization_id      uuid NOT NULL,
    site_id              uuid NOT NULL,
    expected_computer_id uuid NOT NULL REFERENCES trmm_expected_computers (id) ON DELETE CASCADE,
    trmm_agent_id        text NOT NULL,
    hostname             text NOT NULL,
    -- The deployment token's ID, never the token.
    token_id             uuid NOT NULL,
    platform             text NOT NULL DEFAULT '' CHECK (platform IN ('', 'windows', 'linux')),
    -- The SHA-256 of the installer body sent, lower-case hex.
    body_sha256          text NOT NULL DEFAULT '' CHECK (body_sha256 = '' OR body_sha256 ~ '^[0-9a-f]{64}$'),
    outcome              text NOT NULL DEFAULT 'queued' CHECK (outcome IN ('queued', 'calling', 'installed', 'already_enrolled',
                             'failed', 'unreachable', 'refused', 'no_answer', 'not_started', 'error')),
    reason               text NOT NULL DEFAULT '' CHECK (reason ~ '^[a-z0-9_]{0,40}$'),
    -- TRMM's answer, cut to 4 KB.
    output               text NOT NULL DEFAULT '' CHECK (octet_length(output) <= 4096),
    exit_code            integer,
    -- The device the installer's answer named, in the computer's site.
    device_id            uuid REFERENCES devices (id) ON DELETE SET NULL,
    started_by           uuid REFERENCES users (id) ON DELETE SET NULL,
    created_at           timestamptz NOT NULL DEFAULT now(),
    called_at            timestamptz,
    finished_at          timestamptz,
    -- Touched while the server running the call is alive; a row left queued
    -- or calling without it belongs to a run that ended with its server.
    heartbeat_at         timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE
);
CREATE INDEX trmm_moves_run ON trmm_moves (run_id);
CREATE INDEX trmm_moves_computer ON trmm_moves (expected_computer_id, created_at DESC);
CREATE INDEX trmm_moves_open ON trmm_moves (heartbeat_at) WHERE outcome IN ('queued', 'calling');
-- A computer is in at most one run that has not called it yet or is calling it.
CREATE UNIQUE INDEX trmm_moves_one_open ON trmm_moves (expected_computer_id) WHERE outcome IN ('queued', 'calling');

ALTER TABLE trmm_imports ENABLE ROW LEVEL SECURITY;
ALTER TABLE trmm_imports FORCE ROW LEVEL SECURITY;
CREATE POLICY trmm_imports_all ON trmm_imports FOR ALL USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON trmm_imports TO easyrmm_app;

-- +goose StatementBegin
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['trmm_links', 'trmm_expected_computers', 'trmm_moves'] LOOP
        EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
        EXECUTE format('ALTER TABLE %I FORCE ROW LEVEL SECURITY', t);
        EXECUTE format('CREATE POLICY %I ON %I FOR ALL USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all())', t || '_write', t);
        EXECUTE format($p$CREATE POLICY %I ON %I FOR SELECT USING (easyrmm_scope_all()
            OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
            OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))$p$, t || '_read', t);
        EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %I TO easyrmm_app', t);
    END LOOP;
END
$$;
-- +goose StatementEnd

-- +goose Down
DROP TABLE IF EXISTS trmm_moves, trmm_expected_computers, trmm_links, trmm_imports;

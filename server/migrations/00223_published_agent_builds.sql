-- The agent builds this server has published, kept across upgrades. A device
-- whose self-update went wrong still holds a recovery copy of the build it
-- ran before, which is the previous release's build; after the server is
-- upgraded that build is no longer in the bundle. The repair of such a device
-- checks its recovery copy against this list, so only a build this server
-- itself bundled is ever trusted (ADR-0069). The server records the bundled
-- builds at every start; builds from before this table existed are not in it.

-- +goose Up
CREATE TABLE published_agent_builds (
    os            text NOT NULL CHECK (length(os) BETWEEN 1 AND 32),
    arch          text NOT NULL CHECK (length(arch) BETWEEN 1 AND 32),
    sha256        text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    version       text NOT NULL DEFAULT '' CHECK (length(version) <= 64),
    -- A stable build: what organizations outside the dev scope are offered.
    -- A build that was only ever bundled for the dev scope is not.
    stable        boolean NOT NULL,
    first_seen_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (os, arch, sha256)
);

ALTER TABLE published_agent_builds ENABLE ROW LEVEL SECURITY;
ALTER TABLE published_agent_builds FORCE ROW LEVEL SECURITY;
CREATE POLICY published_agent_builds_platform ON published_agent_builds
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON published_agent_builds TO easyrmm_app;

-- +goose Down
DROP TABLE IF EXISTS published_agent_builds;

-- API keys for programmatic access (ADR-0088).
--
-- An API key authenticates as a user and inherits their RBAC permissions.
-- The plaintext key is returned once at creation; only its SHA-256 hash is
-- stored. The 8-character prefix identifies the key in listings.

-- +goose Up
CREATE TABLE api_keys (
    id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id     uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    name        text NOT NULL CHECK (length(name) BETWEEN 1 AND 120),
    key_prefix  text NOT NULL CHECK (length(key_prefix) = 8),
    key_hash    bytea NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now(),
    last_used_at timestamptz,
    expires_at  timestamptz,
    revoked_at  timestamptz
);

CREATE INDEX idx_api_keys_user ON api_keys (user_id) WHERE revoked_at IS NULL;
CREATE INDEX idx_api_keys_hash ON api_keys (key_hash) WHERE revoked_at IS NULL;

GRANT SELECT, INSERT, UPDATE, DELETE ON api_keys TO easyrmm_app;

-- +goose Down
DROP TABLE api_keys;

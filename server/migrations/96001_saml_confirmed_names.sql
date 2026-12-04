-- ADR-0061: one entity ID and assertion consumer URL per console name for
-- SAML, as sso_confirmed_names does for OpenID Connect redirect URIs. A
-- sign-in that completed at a name proves the identity provider accepted that
-- name's assertion consumer URL.

-- +goose Up
CREATE TABLE saml_confirmed_names (
    provider_id  uuid NOT NULL REFERENCES saml_providers (id) ON DELETE CASCADE,
    origin       text NOT NULL CHECK (length(origin) BETWEEN 9 AND 300),
    confirmed_at timestamptz NOT NULL DEFAULT now(),
    via          text NOT NULL CHECK (via IN ('seed', 'sign_in')),
    PRIMARY KEY (provider_id, origin)
);
GRANT SELECT, INSERT, UPDATE, DELETE ON saml_confirmed_names TO easyrmm_app;

-- +goose Down
DROP TABLE saml_confirmed_names;

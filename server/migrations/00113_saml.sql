-- +goose Up
-- Single sign-on with SAML 2.0: EasyRMM is the service provider, set up by
-- super administrators against an identity provider such as Entra ID, Okta
-- or Google Workspace. Reached only through the single sign-on service.

CREATE TABLE saml_providers (
    id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name              text NOT NULL UNIQUE CHECK (length(name) BETWEEN 1 AND 64),
    -- Where the identity provider's metadata was read from, if it was.
    metadata_url      text NOT NULL DEFAULT '' CHECK (length(metadata_url) <= 2048),
    entity_id         text NOT NULL CHECK (length(entity_id) BETWEEN 1 AND 2048),
    sso_url           text NOT NULL CHECK (length(sso_url) BETWEEN 8 AND 2048),
    slo_url           text NOT NULL DEFAULT '' CHECK (length(slo_url) <= 2048),
    -- The identity provider's signing certificate(s), PEM. Public.
    certificate       text NOT NULL CHECK (length(certificate) BETWEEN 1 AND 32768),
    -- {"email": "...", "name": "...", "groups": "..."}: attribute names; an
    -- empty one means the usual names are tried.
    attribute_mapping jsonb NOT NULL DEFAULT '{}'::jsonb,
    -- [{"group": "...", "role": "technician", "organizationId": "..."}]
    group_mapping     jsonb NOT NULL DEFAULT '[]'::jsonb,
    allowed_domains   text[] NOT NULL CHECK (cardinality(allowed_domains) BETWEEN 1 AND 50),
    jit_provisioning  boolean NOT NULL DEFAULT false,
    -- While an enabled provider requires it, password sign-in is refused
    -- (super administrators keep it as the way back in).
    require_sso       boolean NOT NULL DEFAULT false,
    trust_mfa         boolean NOT NULL DEFAULT false,
    enabled           boolean NOT NULL DEFAULT true,
    created_at        timestamptz NOT NULL DEFAULT now(),
    updated_at        timestamptz NOT NULL DEFAULT now()
);

-- A SAML account linked to an EasyRMM user: the provider and the assertion's
-- NameID identify it.
CREATE TABLE saml_identities (
    provider_id   uuid NOT NULL REFERENCES saml_providers (id) ON DELETE CASCADE,
    subject       text NOT NULL CHECK (length(subject) BETWEEN 1 AND 255),
    user_id       uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    email         text NOT NULL,
    created_at    timestamptz NOT NULL DEFAULT now(),
    last_used_at  timestamptz,
    PRIMARY KEY (provider_id, subject),
    UNIQUE (provider_id, user_id)
);
CREATE INDEX saml_identities_user_idx ON saml_identities (user_id);

GRANT SELECT, INSERT, UPDATE, DELETE ON saml_providers, saml_identities TO easyrmm_app;

-- +goose Down
DROP TABLE IF EXISTS saml_identities, saml_providers;

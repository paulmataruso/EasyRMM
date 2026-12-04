-- ADR-0061 slice 6: one redirect URI per console name.
--
--   sso_confirmed_names  the console names at which a sign-in through an OpenID
--                        Connect provider has completed, which can happen only
--                        once the provider accepts that name's redirect URI.
--                        A sign-in starts at a name only when it is confirmed
--                        there, or at the primary when the provider has none.
--
-- name_moves.redirect_at is step 4: when the old console name began sending
-- browsers to the new one.

-- +goose Up
CREATE TABLE sso_confirmed_names (
    provider_id  uuid NOT NULL REFERENCES identity_providers (id) ON DELETE CASCADE,
    origin       text NOT NULL CHECK (length(origin) BETWEEN 9 AND 300),
    confirmed_at timestamptz NOT NULL DEFAULT now(),
    -- 'seed' for the name the redirect URI was registered for before this
    -- existed, 'sign_in' for a sign-in that completed there.
    via          text NOT NULL CHECK (via IN ('seed', 'sign_in')),
    PRIMARY KEY (provider_id, origin)
);
GRANT SELECT, INSERT, UPDATE, DELETE ON sso_confirmed_names TO easyrmm_app;

ALTER TABLE name_moves
    ADD COLUMN redirect_at timestamptz,
    ADD COLUMN redirect_by uuid REFERENCES users (id) ON DELETE SET NULL;

-- +goose Down
ALTER TABLE name_moves DROP COLUMN redirect_by, DROP COLUMN redirect_at;
DROP TABLE sso_confirmed_names;

-- ADR-0061 slice 7: passkeys on the new name.
--
-- A credential is tied to the relying party ID it was registered under, which
-- is the console name's host at the time. After a move to a new name, keys
-- under the old ID keep working (the browser asks the old name for its list of
-- related origins) and new keys are registered under the new ID.
--
--   rp_id             the relying party ID the key was registered under. NULL
--                     for keys made before this existed: the ID in force when
--                     the server read them is the one it was configured with
--                     (EASYRMM_PUBLIC_URL's host), which the server fills in.
--   last_used_origin  the console origin the key last worked at, so that a
--                     move can tell which keys have worked at the new name.

-- +goose Up
ALTER TABLE user_webauthn_credentials
    ADD COLUMN rp_id text CHECK (rp_id IS NULL OR length(rp_id) BETWEEN 1 AND 253),
    ADD COLUMN last_used_origin text CHECK (last_used_origin IS NULL OR length(last_used_origin) <= 300);

-- +goose Down
ALTER TABLE user_webauthn_credentials DROP COLUMN last_used_origin, DROP COLUMN rp_id;

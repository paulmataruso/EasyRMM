-- A person's favourite scripts: the Run script menu on a device in the
-- navigation tree lists them. A favourite is a personal preference, so the
-- service reads and writes only the signed-in person's own rows. The row
-- policy adds a second guard: a favourite is visible to a scope only while
-- the script is (the scripts policy applies inside the subquery).

-- +goose Up
CREATE TABLE script_favorites (
    user_id    uuid NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    script_id  uuid NOT NULL REFERENCES scripts (id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, script_id)
);
CREATE INDEX script_favorites_script_idx ON script_favorites (script_id);

ALTER TABLE script_favorites ENABLE ROW LEVEL SECURITY;
ALTER TABLE script_favorites FORCE ROW LEVEL SECURITY;
CREATE POLICY script_favorites_visible ON script_favorites
    USING (EXISTS (SELECT 1 FROM scripts s WHERE s.id = script_id))
    WITH CHECK (EXISTS (SELECT 1 FROM scripts s WHERE s.id = script_id));

GRANT SELECT, INSERT, DELETE ON script_favorites TO easyrmm_app;

-- +goose Down
DROP TABLE IF EXISTS script_favorites;

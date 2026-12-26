-- Session wallpaper designs (ADR-0142). Designs and their pictures belong to
-- the instance, so only the system scope reaches them and the service checks
-- the permission. Which design an organization uses is read and written like
-- the organization itself.

-- +goose Up
CREATE TABLE wallpaper_designs (
    id         uuid PRIMARY KEY,
    name       text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 100),
    -- The exact bytes agents are served, and their SHA-256.
    document   text NOT NULL CHECK (octet_length(document) <= 65536),
    hash       text NOT NULL CHECK (hash ~ '^[0-9a-f]{64}$'),
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX wallpaper_designs_name ON wallpaper_designs (lower(name));

CREATE TABLE wallpaper_assets (
    design_id    uuid NOT NULL REFERENCES wallpaper_designs (id) ON DELETE CASCADE,
    sha256       text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    content_type text NOT NULL CHECK (content_type IN ('image/png', 'image/jpeg')),
    width        integer NOT NULL CHECK (width > 0),
    height       integer NOT NULL CHECK (height > 0),
    data         bytea NOT NULL CHECK (octet_length(data) BETWEEN 1 AND 33554432),
    created_at   timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (design_id, sha256)
);

-- The design of organizations without one of their own; NULL is the built-in
-- picture.
CREATE TABLE wallpaper_settings (
    one               boolean PRIMARY KEY DEFAULT true CHECK (one),
    default_design_id uuid REFERENCES wallpaper_designs (id) ON DELETE SET NULL
);

-- An organization's own choice; NULL is the built-in picture whatever the
-- default. No row follows the default, which deleting a design goes back to.
CREATE TABLE wallpaper_assignments (
    organization_id uuid PRIMARY KEY REFERENCES organizations (id) ON DELETE CASCADE,
    design_id       uuid REFERENCES wallpaper_designs (id) ON DELETE CASCADE
);

-- +goose StatementBegin
DO $$
DECLARE t text;
BEGIN
    FOREACH t IN ARRAY ARRAY['wallpaper_designs', 'wallpaper_assets', 'wallpaper_settings', 'wallpaper_assignments'] LOOP
        EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
        EXECUTE format('ALTER TABLE %I FORCE ROW LEVEL SECURITY', t);
        EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %I TO easyrmm_app', t);
    END LOOP;
    FOREACH t IN ARRAY ARRAY['wallpaper_designs', 'wallpaper_assets', 'wallpaper_settings'] LOOP
        EXECUTE format('CREATE POLICY %I ON %I FOR ALL USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all())', t || '_system', t);
    END LOOP;
END
$$;
-- +goose StatementEnd

CREATE POLICY wallpaper_assignments_read ON wallpaper_assignments FOR SELECT USING (easyrmm_scope_all()
    OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
    OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_read_orgs')));
CREATE POLICY wallpaper_assignments_write ON wallpaper_assignments FOR ALL
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')));

-- +goose Down
DROP TABLE IF EXISTS wallpaper_assignments, wallpaper_settings, wallpaper_assets, wallpaper_designs;

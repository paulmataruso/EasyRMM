-- Documentation pages (ADR-0066, slice 1): pages at an organization, a site
-- or a device, every save kept as a revision, a table of search terms, and
-- attachments that hang off a page. The server stores the source and
-- never renders it. Read with doc.view and written with doc.manage, which the
-- server checks; row-level security keeps each organization's rows to it and
-- site-scoped people to their sites' rows.

-- +goose Up

CREATE TABLE doc_pages (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id         uuid,
    -- A page about one device: its organization and site are the device's.
    device_id       uuid REFERENCES devices (id) ON DELETE CASCADE,
    title           text NOT NULL CHECK (length(title) BETWEEN 1 AND 800),
    format          text NOT NULL CHECK (format IN ('markdown', 'text')),
    body            text NOT NULL DEFAULT '' CHECK (octet_length(body) <= 262144),
    section         text NOT NULL DEFAULT '' CHECK (length(section) <= 400),
    pinned          boolean NOT NULL DEFAULT false,
    -- Readable only with doc.view_restricted (slice 4).
    restricted      boolean NOT NULL DEFAULT false,
    -- The number of the current revision, and a counter that goes up with
    -- every save, coalesced or not (a save names the version it was made from).
    revision        integer NOT NULL DEFAULT 1 CHECK (revision >= 1),
    version         integer NOT NULL DEFAULT 1 CHECK (version >= 1),
    created_by      text NOT NULL DEFAULT '',
    updated_by      text NOT NULL DEFAULT '',
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    deleted_at      timestamptz,
    deleted_by      text,
    UNIQUE (organization_id, id),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE
);
CREATE INDEX doc_pages_org_idx ON doc_pages (organization_id, updated_at DESC) WHERE deleted_at IS NULL;
CREATE INDEX doc_pages_site_idx ON doc_pages (site_id, updated_at DESC) WHERE site_id IS NOT NULL AND deleted_at IS NULL;
CREATE INDEX doc_pages_device_idx ON doc_pages (device_id, updated_at DESC) WHERE device_id IS NOT NULL AND deleted_at IS NULL;
CREATE INDEX doc_pages_trash_idx ON doc_pages (deleted_at) WHERE deleted_at IS NOT NULL;

-- A device's page names the device's own organization and site.
-- +goose StatementBegin
CREATE FUNCTION doc_pages_check_device() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.device_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM devices d WHERE d.id = NEW.device_id AND d.organization_id = NEW.organization_id
            AND d.site_id IS NOT DISTINCT FROM NEW.site_id) THEN
        RAISE EXCEPTION 'a device page belongs to the device''s organization and site' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END
$$;
-- +goose StatementEnd
CREATE TRIGGER doc_pages_check_device BEFORE INSERT OR UPDATE OF device_id, organization_id, site_id ON doc_pages
    FOR EACH ROW EXECUTE FUNCTION doc_pages_check_device();

-- Every save is a revision. The runtime role inserts and reads; the two
-- functions below change one, as the owner.
CREATE TABLE doc_page_revisions (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    page_id         uuid NOT NULL,
    organization_id uuid NOT NULL,
    number          integer NOT NULL CHECK (number >= 1),
    title           text NOT NULL CHECK (length(title) <= 800),
    format          text NOT NULL CHECK (format IN ('markdown', 'text')),
    body            text NOT NULL CHECK (octet_length(body) <= 262144),
    size_bytes      integer NOT NULL CHECK (size_bytes >= 0),
    -- Cleared when the revision is redacted.
    sha256          bytea CHECK (sha256 IS NULL OR length(sha256) = 32),
    author_id       uuid,
    author_name     text NOT NULL DEFAULT '',
    note            text NOT NULL DEFAULT '' CHECK (length(note) <= 500),
    created_at      timestamptz NOT NULL DEFAULT now(),
    last_saved_at   timestamptz NOT NULL DEFAULT now(),
    redacted_at     timestamptz,
    redacted_by     text,
    UNIQUE (page_id, number),
    FOREIGN KEY (organization_id, page_id) REFERENCES doc_pages (organization_id, id) ON DELETE CASCADE
);

-- Fixing what was just saved: a person's save within ten minutes of their
-- own revision, with no one else's between, replaces it. The function
-- refuses anything but the current revision of a page the caller can see.
-- +goose StatementBegin
CREATE FUNCTION easyrmm_doc_revision_coalesce(p_page uuid, p_author uuid, p_title text, p_format text, p_body text, p_sha bytea, p_note text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    r_id uuid;
BEGIN
    -- Visible to the caller through row-level security, which this function's
    -- owner would otherwise skip: the page is read as the caller first.
    IF NOT EXISTS (SELECT 1 FROM public.doc_pages p WHERE p.id = p_page) THEN
        RETURN NULL;
    END IF;
    SELECT v.id INTO r_id FROM public.doc_page_revisions v
        JOIN public.doc_pages p ON p.id = v.page_id AND p.revision = v.number
        WHERE v.page_id = p_page AND v.author_id IS NOT DISTINCT FROM p_author AND v.author_id IS NOT NULL
            AND v.redacted_at IS NULL AND v.created_at > now() - interval '10 minutes'
        FOR UPDATE OF v;
    IF r_id IS NULL THEN
        RETURN NULL;
    END IF;
    UPDATE public.doc_page_revisions SET title = p_title, format = p_format, body = p_body, size_bytes = octet_length(p_body),
        sha256 = p_sha, note = p_note, last_saved_at = now() WHERE id = r_id;
    RETURN r_id;
END
$$;
-- +goose StatementEnd

-- Redacting a revision empties its text for a secret pasted into a page. It
-- refuses the page's current revision, so a person saves a corrected one
-- first.
-- +goose StatementBegin
CREATE FUNCTION easyrmm_doc_revision_redact(p_revision uuid, p_by text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    done integer;
BEGIN
    UPDATE public.doc_page_revisions v SET title = '', body = '', sha256 = NULL, redacted_at = now(), redacted_by = p_by
        WHERE v.id = p_revision AND v.redacted_at IS NULL
            AND EXISTS (SELECT 1 FROM public.doc_pages p WHERE p.id = v.page_id AND p.revision <> v.number);
    GET DIAGNOSTICS done = ROW_COUNT;
    RETURN done = 1;
END
$$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION easyrmm_doc_revision_coalesce(uuid, uuid, text, text, text, bytea, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION easyrmm_doc_revision_redact(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION easyrmm_doc_revision_coalesce(uuid, uuid, text, text, text, bytea, text) TO easyrmm_app;
GRANT EXECUTE ON FUNCTION easyrmm_doc_revision_redact(uuid, text) TO easyrmm_app;

-- Revisions count against the organization's storage (and the deployment's):
-- the size of each body, changed in the same statement that changes it, so
-- that a page that goes with its site or organization gives its space back.
-- +goose StatementBegin
CREATE FUNCTION doc_revisions_count() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    delta bigint;
    org uuid;
BEGIN
    IF TG_OP = 'INSERT' THEN
        delta := octet_length(NEW.body);
        org := NEW.organization_id;
    ELSIF TG_OP = 'UPDATE' THEN
        delta := octet_length(NEW.body) - octet_length(OLD.body);
        org := NEW.organization_id;
    ELSE
        delta := -octet_length(OLD.body);
        org := OLD.organization_id;
    END IF;
    IF delta = 0 THEN
        RETURN NULL;
    END IF;
    IF delta > 0 THEN
        INSERT INTO doc_storage_usage (organization_id, used_bytes) VALUES (org, delta)
            ON CONFLICT (organization_id) DO UPDATE SET used_bytes = doc_storage_usage.used_bytes + delta;
    ELSE
        UPDATE doc_storage_usage SET used_bytes = greatest(0, used_bytes + delta) WHERE organization_id = org;
    END IF;
    UPDATE doc_storage_total SET used_bytes = greatest(0, used_bytes + delta);
    RETURN NULL;
END
$$;
-- +goose StatementEnd
CREATE TRIGGER doc_revisions_count AFTER INSERT OR UPDATE OF body OR DELETE ON doc_page_revisions
    FOR EACH ROW EXECUTE FUNCTION doc_revisions_count();

-- One term per row, and one nullable foreign key per kind of subject, each
-- with ON DELETE CASCADE so a subject's terms go with it. Terms are
-- PostgreSQL's own, taken from the subject's text in the same transaction
-- as the save.
CREATE TABLE doc_search_terms (
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id         uuid,
    restricted      boolean NOT NULL DEFAULT false,
    term            text COLLATE "C" NOT NULL CHECK (length(term) BETWEEN 1 AND 64),
    page_id         uuid REFERENCES doc_pages (id) ON DELETE CASCADE,
    CHECK (num_nonnulls(page_id) = 1)
);
CREATE INDEX doc_search_terms_org_idx ON doc_search_terms (organization_id, term);
CREATE INDEX doc_search_terms_term_idx ON doc_search_terms (term, organization_id);
CREATE INDEX doc_search_terms_page_idx ON doc_search_terms (page_id) WHERE page_id IS NOT NULL;

-- Files can hang off a page.
ALTER TABLE doc_attachments ADD COLUMN page_id uuid;
ALTER TABLE doc_attachments ADD FOREIGN KEY (organization_id, page_id) REFERENCES doc_pages (organization_id, id) ON DELETE CASCADE;
ALTER TABLE doc_attachments ADD CHECK (num_nonnulls(asset_id, page_id) <= 1);
CREATE INDEX doc_attachments_page_idx ON doc_attachments (page_id, uploaded_at DESC) WHERE page_id IS NOT NULL;

ALTER TABLE doc_pages ENABLE ROW LEVEL SECURITY;
ALTER TABLE doc_pages FORCE ROW LEVEL SECURITY;
CREATE POLICY doc_pages_tenant ON doc_pages
    USING (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    );

-- A revision is visible where its page is.
ALTER TABLE doc_page_revisions ENABLE ROW LEVEL SECURITY;
ALTER TABLE doc_page_revisions FORCE ROW LEVEL SECURITY;
CREATE POLICY doc_page_revisions_tenant ON doc_page_revisions
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM doc_pages p WHERE p.id = page_id))
    WITH CHECK (easyrmm_scope_all() OR EXISTS (
        SELECT 1 FROM doc_pages p WHERE p.id = page_id AND p.organization_id = doc_page_revisions.organization_id));

ALTER TABLE doc_search_terms ENABLE ROW LEVEL SECURITY;
ALTER TABLE doc_search_terms FORCE ROW LEVEL SECURITY;
CREATE POLICY doc_search_terms_tenant ON doc_search_terms
    USING (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    );

GRANT SELECT, INSERT, UPDATE, DELETE ON doc_pages, doc_search_terms TO easyrmm_app;
GRANT SELECT, INSERT ON doc_page_revisions TO easyrmm_app;

-- +goose Down
DROP INDEX doc_attachments_page_idx;
ALTER TABLE doc_attachments DROP COLUMN page_id;
DROP TABLE doc_search_terms;
DROP TRIGGER doc_revisions_count ON doc_page_revisions;
DROP FUNCTION doc_revisions_count();
DROP FUNCTION easyrmm_doc_revision_redact(uuid, text);
DROP FUNCTION easyrmm_doc_revision_coalesce(uuid, uuid, text, text, text, bytea, text);
DROP TABLE doc_page_revisions;
DROP TRIGGER doc_pages_check_device ON doc_pages;
DROP FUNCTION doc_pages_check_device();
DROP TABLE doc_pages;

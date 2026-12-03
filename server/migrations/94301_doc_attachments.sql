-- Attachments and diagrams (ADR-0066, slice 3): files kept in PostgreSQL in
-- chunks of 1 MiB beside a metadata row, and the storage each organization
-- and the deployment have used. Read with doc.view and written with
-- doc.manage, which the server checks; row-level security keeps each
-- organization's rows to it and site-scoped people to their sites' rows.

-- +goose Up

-- What each organization's documentation has used, in bytes, and its quota.
-- Changed in the same transaction as what it counts, so that no check has
-- to add up the tables.
CREATE TABLE doc_storage_usage (
    organization_id uuid PRIMARY KEY REFERENCES organizations (id) ON DELETE CASCADE,
    quota_bytes     bigint NOT NULL DEFAULT 1073741824 CHECK (quota_bytes >= 0),
    used_bytes      bigint NOT NULL DEFAULT 0 CHECK (used_bytes >= 0),
    updated_at      timestamptz NOT NULL DEFAULT now()
);
CREATE TRIGGER doc_storage_usage_touch BEFORE UPDATE ON doc_storage_usage
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

-- The sum of every organization's usage, for the deployment's limit (which
-- is the setting doc.storage_limit_bytes). One row, since a sum over the
-- table above would see only the caller's organizations. It holds a number
-- and nothing about any organization, so every caller reads it.
CREATE TABLE doc_storage_total (
    only_row   boolean PRIMARY KEY DEFAULT true CHECK (only_row),
    used_bytes bigint NOT NULL DEFAULT 0 CHECK (used_bytes >= 0)
);
INSERT INTO doc_storage_total (used_bytes)
VALUES (0);

-- An attachment belongs to the organization (site_id and asset_id empty),
-- to one of its sites (site_id), or to an asset (asset_id, with the asset's
-- site in site_id). Immutable: a new version is a new upload that names the
-- one it replaces.
CREATE TABLE doc_attachments (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id         uuid,
    asset_id        uuid,
    name            text NOT NULL CHECK (length(name) BETWEEN 1 AND 255),
    content_type    text NOT NULL CHECK (length(content_type) <= 100),
    size_bytes      bigint NOT NULL CHECK (size_bytes >= 0),
    sha256          bytea NOT NULL CHECK (length(sha256) = 32),
    chunk_count     integer NOT NULL CHECK (chunk_count >= 0),
    thumbnail       bytea CHECK (thumbnail IS NULL OR length(thumbnail) <= 65536),
    replaces_id     uuid REFERENCES doc_attachments (id) ON DELETE SET NULL (replaces_id),
    uploaded_by     uuid,
    uploaded_at     timestamptz NOT NULL DEFAULT now(),
    deleted_at      timestamptz,
    deleted_by      uuid,
    UNIQUE (organization_id, id),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE,
    CHECK (asset_id IS NULL OR site_id IS NOT NULL)
);
-- An asset's own composite key, so that an attachment names the asset's
-- organization and site, and follows the asset if it ever changes site.
ALTER TABLE assets ADD CONSTRAINT assets_org_site_id_key UNIQUE (organization_id, site_id, id);
ALTER TABLE doc_attachments ADD FOREIGN KEY (organization_id, site_id, asset_id)
    REFERENCES assets (organization_id, site_id, id) ON DELETE CASCADE ON UPDATE CASCADE;
CREATE INDEX doc_attachments_org_idx ON doc_attachments (organization_id, uploaded_at DESC);
CREATE INDEX doc_attachments_site_idx ON doc_attachments (site_id, uploaded_at DESC) WHERE site_id IS NOT NULL AND asset_id IS NULL;
CREATE INDEX doc_attachments_asset_idx ON doc_attachments (asset_id, uploaded_at DESC) WHERE asset_id IS NOT NULL;
CREATE INDEX doc_attachments_trash_idx ON doc_attachments (deleted_at) WHERE deleted_at IS NOT NULL;

CREATE TABLE doc_attachment_chunks (
    attachment_id   uuid NOT NULL,
    organization_id uuid NOT NULL,
    seq             integer NOT NULL CHECK (seq >= 0),
    data            bytea NOT NULL CHECK (length(data) BETWEEN 1 AND 1048576),
    PRIMARY KEY (attachment_id, seq),
    FOREIGN KEY (organization_id, attachment_id) REFERENCES doc_attachments (organization_id, id) ON DELETE CASCADE
);

-- Whatever leaves the table, by purging the trash or because its site or
-- organization is deleted, leaves the totals.
-- +goose StatementBegin
CREATE FUNCTION doc_attachments_uncount() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE doc_storage_usage SET used_bytes = greatest(0, used_bytes - (OLD.size_bytes + coalesce(length(OLD.thumbnail), 0)))
        WHERE organization_id = OLD.organization_id;
    UPDATE doc_storage_total SET used_bytes = greatest(0, used_bytes - (OLD.size_bytes + coalesce(length(OLD.thumbnail), 0)));
    RETURN OLD;
END
$$;
-- +goose StatementEnd
CREATE TRIGGER doc_attachments_uncount AFTER DELETE ON doc_attachments
    FOR EACH ROW EXECUTE FUNCTION doc_attachments_uncount();

-- A site-scoped person's upload counts against the organization's usage,
-- which they see through one of the organization's sites.
-- Not FORCEd on the two tables the trigger above changes: a row that goes
-- because its site or organization is deleted is removed by a foreign key's
-- action, which runs as the table's owner, and the owner must reach these
-- counts then. The application role is held to the policy as always.
ALTER TABLE doc_storage_usage ENABLE ROW LEVEL SECURITY;
CREATE POLICY doc_storage_usage_tenant ON doc_storage_usage
    USING (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR EXISTS (SELECT 1 FROM sites s WHERE s.organization_id = doc_storage_usage.organization_id)
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR EXISTS (SELECT 1 FROM sites s WHERE s.organization_id = doc_storage_usage.organization_id)
    );

ALTER TABLE doc_storage_total ENABLE ROW LEVEL SECURITY;
CREATE POLICY doc_storage_total_all ON doc_storage_total USING (true) WITH CHECK (true);

ALTER TABLE doc_attachments ENABLE ROW LEVEL SECURITY;
ALTER TABLE doc_attachments FORCE ROW LEVEL SECURITY;
CREATE POLICY doc_attachments_tenant ON doc_attachments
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

-- A chunk is visible and writable where its attachment is.
ALTER TABLE doc_attachment_chunks ENABLE ROW LEVEL SECURITY;
ALTER TABLE doc_attachment_chunks FORCE ROW LEVEL SECURITY;
CREATE POLICY doc_attachment_chunks_tenant ON doc_attachment_chunks
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM doc_attachments a WHERE a.id = attachment_id))
    WITH CHECK (easyrmm_scope_all() OR EXISTS (
        SELECT 1 FROM doc_attachments a WHERE a.id = attachment_id AND a.organization_id = doc_attachment_chunks.organization_id));

GRANT SELECT, INSERT, UPDATE, DELETE ON doc_storage_usage, doc_attachments, doc_attachment_chunks TO easyrmm_app;
GRANT SELECT, UPDATE ON doc_storage_total TO easyrmm_app;

-- +goose Down
DROP TABLE doc_attachment_chunks;
DROP TRIGGER doc_attachments_uncount ON doc_attachments;
DROP FUNCTION doc_attachments_uncount();
DROP TABLE doc_attachments;
ALTER TABLE assets DROP CONSTRAINT assets_org_site_id_key;
DROP TABLE doc_storage_total;
DROP TABLE doc_storage_usage;

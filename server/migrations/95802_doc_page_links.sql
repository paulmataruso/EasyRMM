-- Pages linked to assets (ADR-0066, slice 2): a page says which assets it is
-- about, and an asset lists its pages. Each link names the organization twice
-- through composite foreign keys, so a page cannot be linked to another
-- organization's asset, and goes with its page or its asset. A link is seen
-- where its page and its asset are: the policy reads through both, so a
-- restricted page's links are hidden from everyone who cannot see the page.

-- +goose Up

CREATE TABLE doc_page_links (
    page_id         uuid NOT NULL,
    asset_id        uuid NOT NULL,
    organization_id uuid NOT NULL,
    created_by      text NOT NULL DEFAULT '',
    created_at      timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (page_id, asset_id),
    FOREIGN KEY (organization_id, page_id) REFERENCES doc_pages (organization_id, id) ON DELETE CASCADE,
    FOREIGN KEY (organization_id, asset_id) REFERENCES assets (organization_id, id) ON DELETE CASCADE
);
CREATE INDEX doc_page_links_asset_idx ON doc_page_links (asset_id, page_id);

ALTER TABLE doc_page_links ENABLE ROW LEVEL SECURITY;
ALTER TABLE doc_page_links FORCE ROW LEVEL SECURITY;
CREATE POLICY doc_page_links_tenant ON doc_page_links
    USING (
        easyrmm_scope_all()
        OR (EXISTS (SELECT 1 FROM doc_pages p WHERE p.id = page_id)
            AND EXISTS (SELECT 1 FROM assets a WHERE a.id = asset_id))
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR (EXISTS (SELECT 1 FROM doc_pages p WHERE p.id = page_id AND p.organization_id = doc_page_links.organization_id)
            AND EXISTS (SELECT 1 FROM assets a WHERE a.id = asset_id AND a.organization_id = doc_page_links.organization_id))
    );

GRANT SELECT, INSERT, DELETE ON doc_page_links TO easyrmm_app;

-- +goose Down

DROP TABLE doc_page_links;

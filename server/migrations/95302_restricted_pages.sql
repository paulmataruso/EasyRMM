-- Restricted pages (ADR-0066, slice 4): a page marked restricted is read
-- only with doc.view_restricted (Site Administrators and above). The
-- policies hide it, so that no path can leak one through a check it
-- forgot: the page, its revisions and its attachments (and so their
-- chunks) read through the page, and the terms carry the page's flag.
-- The settings easyrmm.scope_restricted_orgs and _sites are set for every
-- transaction from the caller's roles.

-- +goose Up

DROP POLICY doc_pages_tenant ON doc_pages;
CREATE POLICY doc_pages_tenant ON doc_pages
    USING (
        (
            easyrmm_scope_all()
            OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
            OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
        ) AND (
            NOT restricted
            OR easyrmm_scope_all()
            OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_restricted_orgs'))
            OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_restricted_sites'))
        )
    )
    WITH CHECK (
        (
            easyrmm_scope_all()
            OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
            OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
        ) AND (
            NOT restricted
            OR easyrmm_scope_all()
            OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_restricted_orgs'))
            OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_restricted_sites'))
        )
    );

DROP POLICY doc_search_terms_tenant ON doc_search_terms;
CREATE POLICY doc_search_terms_tenant ON doc_search_terms
    USING (
        (
            easyrmm_scope_all()
            OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
            OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
        ) AND (
            NOT restricted
            OR easyrmm_scope_all()
            OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_restricted_orgs'))
            OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_restricted_sites'))
        )
    )
    WITH CHECK (
        (
            easyrmm_scope_all()
            OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
            OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
        ) AND (
            NOT restricted
            OR easyrmm_scope_all()
            OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_restricted_orgs'))
            OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_restricted_sites'))
        )
    );

-- An attachment of a page is read where its page is.
DROP POLICY doc_attachments_tenant ON doc_attachments;
CREATE POLICY doc_attachments_tenant ON doc_attachments
    USING (
        (
            easyrmm_scope_all()
            OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
            OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
        ) AND (
            page_id IS NULL OR easyrmm_scope_all()
            OR EXISTS (SELECT 1 FROM doc_pages p WHERE p.id = doc_attachments.page_id)
        )
    )
    WITH CHECK (
        (
            easyrmm_scope_all()
            OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
            OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
        ) AND (
            page_id IS NULL OR easyrmm_scope_all()
            OR EXISTS (SELECT 1 FROM doc_pages p WHERE p.id = doc_attachments.page_id)
        )
    );

-- +goose Down
DROP POLICY doc_attachments_tenant ON doc_attachments;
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
DROP POLICY doc_search_terms_tenant ON doc_search_terms;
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
DROP POLICY doc_pages_tenant ON doc_pages;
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

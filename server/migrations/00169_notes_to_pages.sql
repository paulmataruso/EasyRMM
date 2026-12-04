-- Organization and site notes become pages (ADR-0066, slice 1). Each
-- non-empty `notes` is copied into a plain-text page titled "Notes" at the
-- same level, as its first revision, authored by `migration`, with search
-- terms taken as a page's are (lines that look like secrets are left out).
-- One `doc_page.create` is recorded for each organization with the number of
-- pages made there. The two `notes` columns are then dropped: a second place
-- for free text beside pages would be two of the same thing.

-- +goose Up

SELECT set_config('easyrmm.scope_all', 'on', true);

-- +goose StatementBegin
DO $$
DECLARE
    rec record;
BEGIN
    -- No temporary table: the role that runs migrations need not hold the
    -- privilege to make one. The pages this migration makes are the ones
    -- authored by `migration` and titled Notes; none exists before it.
    WITH src AS (
        SELECT o.id AS org, NULL::uuid AS site, o.notes
          FROM organizations o WHERE btrim(o.notes) <> ''
        UNION ALL
        SELECT s.organization_id, s.id, s.notes
          FROM sites s WHERE btrim(s.notes) <> ''
    )
    INSERT INTO doc_pages (organization_id, site_id, title, format, body, created_by, updated_by)
    SELECT org, site, 'Notes', 'text', notes, 'migration', 'migration' FROM src;

    INSERT INTO doc_page_revisions (page_id, organization_id, number, title, format, body, size_bytes, sha256, author_name, note)
    SELECT page_id, organization_id, 1, 'Notes', 'text', body, octet_length(body), sha256(convert_to(body, 'UTF8')),
           'migration', 'Moved from the notes field'
      FROM (SELECT id AS page_id, organization_id, site_id, body FROM doc_pages WHERE created_by = 'migration' AND title = 'Notes') moved_notes;

    -- Terms: the title and every line that does not look like a secret. The
    -- patterns are those of internal/secrettext; a note with a private key
    -- block is indexed by its title alone.
    INSERT INTO doc_search_terms (organization_id, site_id, restricted, term, page_id)
    SELECT m.organization_id, m.site_id, false, t.term, m.page_id
      FROM (SELECT id AS page_id, organization_id, site_id, body FROM doc_pages WHERE created_by = 'migration' AND title = 'Notes') m
      CROSS JOIN LATERAL (
        SELECT DISTINCT term FROM (
            SELECT unnest(tsvector_to_array(to_tsvector('simple', 'Notes' || E'\n' || CASE
                WHEN m.body ~* 'PRIVATE KEY' THEN ''
                ELSE coalesce((
                    SELECT string_agg(l, E'\n') FROM regexp_split_to_table(m.body, E'\n') AS l
                     WHERE NOT (l ~* '\y(password|passwd|pwd|passcode|pin|secret|api[ _-]?key|token)\y[[:blank:]]*[:=][[:blank:]]*\S'
                             OR l ~ '\yert_[A-Za-z0-9_-]{16,}'
                             OR l ~ '\y(AKIA|ASIA)[0-9A-Z]{16}\y'
                             OR l ~ '\ygh[pousr]_[A-Za-z0-9]{36,}\y'
                             OR l ~ '\yxox[abposr]-[A-Za-z0-9-]{10,}'
                             OR l ~ '\yeyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}')
                ), '') END))) AS term
        ) x WHERE octet_length(term) <= 64 LIMIT 10000
      ) t;

    FOR rec IN SELECT organization_id, count(*) AS n FROM (SELECT id AS page_id, organization_id, site_id, body FROM doc_pages WHERE created_by = 'migration' AND title = 'Notes') moved_notes GROUP BY organization_id LOOP
        PERFORM public.easyrmm_audit_append(now(), 'system', NULL, 'migration', rec.organization_id, NULL, NULL,
            'doc_page.create', 'organization', rec.organization_id::text, 'success', NULL, '',
            jsonb_build_object('count', rec.n, 'source', 'notes', 'title', 'Notes'));
    END LOOP;
END
$$;
-- +goose StatementEnd

ALTER TABLE organizations DROP COLUMN notes;
ALTER TABLE sites DROP COLUMN notes;

-- +goose Down

SELECT set_config('easyrmm.scope_all', 'on', true);

ALTER TABLE organizations ADD COLUMN notes text NOT NULL DEFAULT '' CHECK (length(notes) <= 10000);
ALTER TABLE sites ADD COLUMN notes text NOT NULL DEFAULT '' CHECK (length(notes) <= 10000);

-- The first revision of each page the migration made goes back into the field.
UPDATE organizations o SET notes = left(r.body, 10000)
  FROM doc_pages p JOIN doc_page_revisions r ON r.page_id = p.id AND r.number = 1
 WHERE p.organization_id = o.id AND p.site_id IS NULL AND p.device_id IS NULL AND p.title = 'Notes' AND p.created_by = 'migration';
UPDATE sites s SET notes = left(r.body, 10000)
  FROM doc_pages p JOIN doc_page_revisions r ON r.page_id = p.id AND r.number = 1
 WHERE p.site_id = s.id AND p.device_id IS NULL AND p.title = 'Notes' AND p.created_by = 'migration';

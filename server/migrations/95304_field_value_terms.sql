-- Custom field values are searched (ADR-0066, slice 6, "searchable"): a
-- term for each word of a value, in the table of search terms, with the
-- value as its subject. Values already stored get their terms here; from now
-- on they are written in the transaction that writes the value.

-- +goose Up

ALTER TABLE doc_search_terms ADD COLUMN custom_field_value_id uuid REFERENCES custom_field_values (id) ON DELETE CASCADE;
ALTER TABLE doc_search_terms DROP CONSTRAINT doc_search_terms_subject_check;
ALTER TABLE doc_search_terms ADD CONSTRAINT doc_search_terms_subject_check CHECK (num_nonnulls(page_id, credential_id, custom_field_value_id) = 1);
CREATE INDEX doc_search_terms_value_idx ON doc_search_terms (custom_field_value_id) WHERE custom_field_value_id IS NOT NULL;

INSERT INTO doc_search_terms (organization_id, site_id, term, custom_field_value_id)
SELECT v.organization_id, coalesce(v.site_id, c.site_id, a.site_id), x.t, v.id
FROM custom_field_values v
LEFT JOIN contacts c ON c.id = v.contact_id
LEFT JOIN assets a ON a.id = v.asset_id
CROSS JOIN LATERAL (
    SELECT DISTINCT unnest(tsvector_to_array(to_tsvector('simple', v.value))) AS t
) x
WHERE octet_length(x.t) <= 64;

-- +goose Down
DROP INDEX doc_search_terms_value_idx;
ALTER TABLE doc_search_terms DROP CONSTRAINT doc_search_terms_subject_check;
ALTER TABLE doc_search_terms DROP COLUMN custom_field_value_id;
ALTER TABLE doc_search_terms ADD CONSTRAINT doc_search_terms_subject_check CHECK (num_nonnulls(page_id, credential_id) = 1);

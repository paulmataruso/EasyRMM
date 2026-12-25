-- The audit page and the dashboard show people's entries by default. They are a
-- small part of a log that is mostly EasyRMM's own automatic reads, so finding
-- the newest of them needs an index by actor type, in the page's order. The
-- records and the hash chain are not touched.

-- +goose Up
CREATE INDEX audit_log_actor_type_idx ON audit_log (actor_type, id DESC);

-- +goose Down
DROP INDEX audit_log_actor_type_idx;

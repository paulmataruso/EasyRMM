-- A detection the evaluator handled again because the main database was
-- restored from a backup older than its alerts (ADR-0060, Detections): the
-- alerts it opens are marked replayed and notify nobody.

-- +goose Up
ALTER TABLE log_detections ADD COLUMN replay boolean NOT NULL DEFAULT false;

-- +goose Down
ALTER TABLE log_detections DROP COLUMN replay;

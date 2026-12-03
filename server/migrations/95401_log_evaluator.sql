-- The detections evaluator's position and rollback marking (ADR-0060, Detections).
--
-- The log store holds each match of a detection with a flag that the
-- evaluator has seen it; the alerts are here. Restoring only one of the two
-- (the host updater's rollback restores the main database from its backup)
-- leaves them out of step. The evaluator therefore writes, in the transaction
-- that opens the alerts, the highest match it handled and the identity of the
-- store it handled it in. A store that has handled more than this says the
-- alerts after the position were discarded: those matches are evaluated again
-- and the alerts they open are marked replayed, so that nobody is told twice
-- about events received before the rollback.

-- +goose Up
CREATE TABLE log_evaluator (
    singleton      boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    store_identity text NOT NULL DEFAULT '',
    position       bigint NOT NULL DEFAULT 0 CHECK (position >= 0),
    updated_at     timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE log_evaluator ENABLE ROW LEVEL SECURITY;
ALTER TABLE log_evaluator FORCE ROW LEVEL SECURITY;
CREATE POLICY log_evaluator_system ON log_evaluator TO easyrmm_app
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
CREATE POLICY log_evaluator_owner ON log_evaluator TO easyrmm_owner USING (true) WITH CHECK (true);
GRANT SELECT, INSERT, UPDATE ON log_evaluator TO easyrmm_app;

ALTER TABLE alerts ADD COLUMN replayed boolean NOT NULL DEFAULT false;

-- +goose Down
ALTER TABLE alerts DROP COLUMN replayed;
DROP TABLE log_evaluator;

-- ADR-0081, amended 2026-12-03: after the keystore is restored from its recovery
-- file, every escrowed key is checked again, to see that it still opens under the
-- restored keystore. A run marks the verified records (recheck = 'due'); the
-- server's loop has the keystore open each (the same check an upload gets) and
-- records the answer:
--   ok          the record opens and carries its fingerprint
--   failed      the keystore opened the organization's key and the record does
--               not match: the device must escrow it again
--   unreadable  the keystore cannot open the organization's key (a KEK version
--               the restore did not bring back): escrowing again cannot help
--               until that version is restored
-- No key, ciphertext or fingerprint is added; these are verdicts only.

-- +goose Up
ALTER TABLE recovery_key_escrows
    ADD COLUMN recheck      text CHECK (recheck IN ('due', 'ok', 'failed', 'unreadable')),
    ADD COLUMN rechecked_at timestamptz;

CREATE INDEX recovery_key_escrows_recheck_idx ON recovery_key_escrows (created_at) WHERE recheck = 'due';

-- One row per run of the re-check: who asked (or "restore"), when, and when the
-- last record was settled. It holds no organization data.
CREATE TABLE keystore_recheck_runs (
    id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    started_at  timestamptz NOT NULL DEFAULT now(),
    started_by  text NOT NULL CHECK (length(started_by) <= 256),
    reason      text NOT NULL CHECK (reason IN ('restore', 'requested')),
    records     integer NOT NULL CHECK (records >= 0),
    finished_at timestamptz
);
GRANT SELECT, INSERT, UPDATE, DELETE ON keystore_recheck_runs TO easyrmm_app;

-- +goose Down
DROP TABLE keystore_recheck_runs;
DROP INDEX recovery_key_escrows_recheck_idx;
ALTER TABLE recovery_key_escrows DROP COLUMN rechecked_at, DROP COLUMN recheck;

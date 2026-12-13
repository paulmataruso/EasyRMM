-- Feature 11 slices 4-5: failure notices, retrying only what failed, approval of
-- sensitive tasks, and the execution report of a run.
--
--   automation_runs.only_devices    a retry run's devices: it reaches these and no others.
--   automation_runs.retry_of        the run a retry run retries; a run is retried once.
--   automation_runs.outcome         what the run's jobs came to once all had ended
--                                   (succeeded, partial, failed); empty until then.
--   automation_runs.report          the execution report: counts and each device's result.
--   automation_runs.failed_devices  the devices whose job failed, timed out, was lost or expired:
--                                   what a retry reaches.
--   automation_runs.assessed_at     when the report was written; null while jobs are still open.
--   automations.approved_*          the second person's approval of a sensitive task, bound to a
--                                   fingerprint of what it does and to whom; any change to those
--                                   takes the approval away. 'legacy' is a task that existed
--                                   before approvals: it keeps running until its step or
--                                   targets change.

-- +goose Up
ALTER TABLE automation_runs
    ADD COLUMN only_devices   uuid[] NOT NULL DEFAULT '{}',
    ADD COLUMN retry_of       uuid REFERENCES automation_runs (id) ON DELETE SET NULL,
    ADD COLUMN outcome        text NOT NULL DEFAULT '' CHECK (outcome IN ('', 'succeeded', 'partial', 'failed')),
    ADD COLUMN report         jsonb,
    ADD COLUMN failed_devices uuid[] NOT NULL DEFAULT '{}',
    ADD COLUMN assessed_at    timestamptz;
CREATE UNIQUE INDEX automation_runs_retry_key ON automation_runs (retry_of) WHERE retry_of IS NOT NULL;
CREATE INDEX automation_runs_unassessed_idx ON automation_runs (completed_at) WHERE assessed_at IS NULL AND completed_at IS NOT NULL;
CREATE INDEX automation_runs_window_idx ON automation_runs (scheduled_for);

ALTER TABLE automations
    ADD COLUMN approved_by          uuid REFERENCES users (id) ON DELETE SET NULL,
    ADD COLUMN approved_at          timestamptz,
    ADD COLUMN approved_fingerprint text NOT NULL DEFAULT '' CHECK (length(approved_fingerprint) <= 64);

-- Tasks that already exist keep running: approval starts with the next change to what they do.
UPDATE automations SET approved_fingerprint = 'legacy', approved_by = owner_id, approved_at = now()
    WHERE step_kind IN ('restart', 'shutdown', 'service', 'software');

-- One open alert per computer and task: the server's "a scheduled task failed here".
CREATE UNIQUE INDEX alerts_task_failed_key ON alerts (device_id, kind, subject)
    WHERE kind = 'task_failed' AND status <> 'resolved';

-- +goose Down
DROP INDEX alerts_task_failed_key;
DELETE FROM alerts WHERE kind = 'task_failed';
ALTER TABLE automations DROP COLUMN approved_fingerprint, DROP COLUMN approved_at, DROP COLUMN approved_by;
DROP INDEX automation_runs_window_idx;
DROP INDEX automation_runs_unassessed_idx;
DROP INDEX automation_runs_retry_key;
ALTER TABLE automation_runs DROP COLUMN assessed_at, DROP COLUMN failed_devices, DROP COLUMN report, DROP COLUMN outcome,
    DROP COLUMN retry_of, DROP COLUMN only_devices;

-- Drive self-tests on a schedule (ADR-0065, slice 7): a scheduled task may have
-- the step "selftest", which starts a short or an extended self-test on each
-- disk of the devices it reaches. Its step holds {"action": "short" |
-- "extended", "platform": "" | "windows" | "linux"}. Nothing else changes: the
-- task, its window, stagger, owner and run history are the scheduler's.

-- +goose Up
ALTER TABLE automations
    DROP CONSTRAINT automations_step_kind_check,
    ADD CONSTRAINT automations_step_kind_check CHECK (step_kind IN ('script', 'software', 'restart', 'shutdown', 'service', 'selftest'));

-- +goose Down
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM automations WHERE step_kind = 'selftest';
ALTER TABLE automations
    DROP CONSTRAINT automations_step_kind_check,
    ADD CONSTRAINT automations_step_kind_check CHECK (step_kind IN ('script', 'software', 'restart', 'shutdown', 'service'));

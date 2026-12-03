-- ADR-0093: a run waiting in a delay is a row that any server resumes when
-- the delay is over, so a restart no longer loses it. Device offline events
-- are announced once each time a device goes quiet.

-- +goose Up
ALTER TABLE automation_executions DROP CONSTRAINT automation_executions_state_check;
ALTER TABLE automation_executions ADD CONSTRAINT automation_executions_state_check
    CHECK (state IN ('running', 'waiting', 'completed', 'failed'));
ALTER TABLE automation_executions
    ADD COLUMN resume_at    timestamptz,
    ADD COLUMN resume_queue jsonb,
    ADD COLUMN resume_seq   integer;
CREATE INDEX automation_executions_waiting_idx ON automation_executions (resume_at) WHERE state = 'waiting';

ALTER TABLE automation_execution_steps DROP CONSTRAINT automation_execution_steps_state_check;
ALTER TABLE automation_execution_steps ADD CONSTRAINT automation_execution_steps_state_check
    CHECK (state IN ('pending', 'running', 'waiting', 'completed', 'failed', 'skipped'));

-- The agent_online_until value an offline event was announced for. A device
-- is announced offline once per online window; its next heartbeat says it
-- is back, once, when that window was announced. Devices already quiet when
-- this runs count as announced.
ALTER TABLE devices ADD COLUMN offline_announced_until timestamptz;
UPDATE devices SET offline_announced_until = agent_online_until WHERE agent_online_until < now();

-- +goose Down
ALTER TABLE devices DROP COLUMN offline_announced_until;
ALTER TABLE automation_execution_steps DROP CONSTRAINT automation_execution_steps_state_check;
ALTER TABLE automation_execution_steps ADD CONSTRAINT automation_execution_steps_state_check
    CHECK (state IN ('pending', 'running', 'completed', 'failed', 'skipped'));
DROP INDEX automation_executions_waiting_idx;
ALTER TABLE automation_executions DROP COLUMN resume_at, DROP COLUMN resume_queue, DROP COLUMN resume_seq;
ALTER TABLE automation_executions DROP CONSTRAINT automation_executions_state_check;
ALTER TABLE automation_executions ADD CONSTRAINT automation_executions_state_check
    CHECK (state IN ('running', 'completed', 'failed'));

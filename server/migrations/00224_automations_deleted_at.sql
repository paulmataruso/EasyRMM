-- A finished or canceled scheduled task can be deleted from the list. The row stays, hidden, so its runs and the
-- audit trail keep their record.

-- +goose Up
ALTER TABLE automations ADD COLUMN deleted_at timestamptz;

-- +goose Down
ALTER TABLE automations DROP COLUMN deleted_at;

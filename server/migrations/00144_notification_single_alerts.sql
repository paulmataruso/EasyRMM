-- A rule may ask for each alert to be sent on its own to Slack and Teams
-- channels, instead of in a digest (ADR-0053). Generic webhooks always get
-- one event per alert, so the setting does nothing there.

-- +goose Up
ALTER TABLE notification_rules ADD COLUMN single_alerts boolean NOT NULL DEFAULT false;
ALTER TABLE alert_notifications ADD COLUMN single_alerts boolean NOT NULL DEFAULT false;

-- +goose Down
ALTER TABLE alert_notifications DROP COLUMN single_alerts;
ALTER TABLE notification_rules DROP COLUMN single_alerts;

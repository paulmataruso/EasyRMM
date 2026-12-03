-- Slack and Microsoft Teams channels (ADR-0053, slice 5). Both are a sealed
-- web address (the address is the secret) and nothing else; the host and
-- port columns of a webhook hold their destination too.

-- +goose Up
ALTER TABLE notification_channels DROP CONSTRAINT notification_channels_kind_check;
ALTER TABLE notification_channels ADD CONSTRAINT notification_channels_kind_check
    CHECK (kind IN ('email', 'webhook', 'slack', 'teams'));

-- +goose Down
DELETE FROM notification_channels WHERE kind IN ('slack', 'teams');
ALTER TABLE notification_channels DROP CONSTRAINT notification_channels_kind_check;
ALTER TABLE notification_channels ADD CONSTRAINT notification_channels_kind_check
    CHECK (kind IN ('email', 'webhook'));

-- The store's size cap and an organization's share of it (ADR-0060, "Ingest
-- stops before the disk fills"): the cap is the platform's row, the share an
-- organization's. A null inherits: no cap, and a share of twice the
-- organization's part of all devices.

-- +goose Up
ALTER TABLE log_settings
    ADD COLUMN max_size_bytes bigint CHECK (max_size_bytes BETWEEN 1073741824 AND 1125899906842624),
    ADD COLUMN share_percent  integer CHECK (share_percent BETWEEN 1 AND 100);

-- +goose Down
ALTER TABLE log_settings DROP COLUMN share_percent, DROP COLUMN max_size_bytes;

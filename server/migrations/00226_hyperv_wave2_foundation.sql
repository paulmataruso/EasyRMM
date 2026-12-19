-- Hyper-V wave 2 foundation (WP-X external switches, WP-I ISO download, WP-R Replica): the one shared schema change.
-- "Allow unencrypted Hyper-V replica": wave 2 replicates over Kerberos/HTTP, which is not encrypted on the wire, so an
-- organization must opt in; off by default, and the server refuses replica_enable and replica_configure_host while it is off.
-- It sits on organizations beside hyperv_reboot_hold_hours, the other Hyper-V organization setting.
--
-- Nothing else is added on purpose: hyperv_operations.kind is checked by pattern only and action is free text, and audit
-- action names are not enumerated in the database, so the new operation kinds and actions need no constraint change.

-- +goose Up
ALTER TABLE organizations ADD COLUMN hyperv_allow_unencrypted_replica boolean NOT NULL DEFAULT false;

-- +goose Down
ALTER TABLE organizations DROP COLUMN hyperv_allow_unencrypted_replica;

-- Linux firewall (ADR-0101, FW2): what the rule form's drop-downs offer, as the computer last listed it.
-- The rules column already holds each rule as a JSON object; the new per-rule fields (editable, fields, why,
-- owner) are worked out when the rules are read, so they need no column.

-- +goose Up

ALTER TABLE linux_firewall_snapshots
    ADD COLUMN zones jsonb NOT NULL DEFAULT '[]',
    ADD COLUMN services jsonb NOT NULL DEFAULT '[]',
    ADD COLUMN interfaces jsonb NOT NULL DEFAULT '[]',
    ADD COLUMN ssh_ports jsonb NOT NULL DEFAULT '[]';

-- +goose Down

ALTER TABLE linux_firewall_snapshots DROP COLUMN zones, DROP COLUMN services, DROP COLUMN interfaces, DROP COLUMN ssh_ports;

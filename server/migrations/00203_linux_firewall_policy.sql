-- Linux firewall policy wizard (ADR-0101, FW3L): the SSH ports the computer last reported. The wizard builds its
-- ssh rule on these, never on the library's port 22.

-- +goose Up

ALTER TABLE linux_firewall_snapshots
    ADD COLUMN ssh_ports jsonb NOT NULL DEFAULT '[]' CHECK (jsonb_typeof(ssh_ports) = 'array');

-- +goose Down

ALTER TABLE linux_firewall_snapshots DROP COLUMN ssh_ports;

-- ADR-0061: whether the agent announced it can verify a chain for a host other
-- than the one it connects to (tls.trust.host.v1). Step 1's gate lists the
-- computers whose agent cannot be asked about the new name.

-- +goose Up
ALTER TABLE device_tls_state ADD COLUMN host_capable boolean NOT NULL DEFAULT false;

-- +goose Down
ALTER TABLE device_tls_state DROP COLUMN host_capable;

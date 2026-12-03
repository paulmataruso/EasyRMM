-- Taking an authority out of the agents' trust (ADR-0057, the end of the
-- replacement of EasyRMM's own certificate authority). A trust instruction
-- already adds certificates (add_certs); it now also names, by SHA-256
-- fingerprint, certificates the agent removes from its CA file once every
-- target chain verifies without them.

-- +goose Up
ALTER TABLE device_tls_trust
    ADD COLUMN remove_certs jsonb NOT NULL DEFAULT '[]';

-- +goose Down
ALTER TABLE device_tls_trust
    DROP COLUMN IF EXISTS remove_certs;

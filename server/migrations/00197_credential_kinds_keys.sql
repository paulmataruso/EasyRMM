-- Keys and backup passwords in the keystore (WP-K, owner plan 2026-12-05):
-- three credential kinds the system makes (SSH private keys, a computer's SSH
-- host keys, the password of a CA backup that holds its key), and room for a
-- sealed secret of up to 8,192 bytes (ciphertext 8,208) where a typed one
-- stays at 1,000.

-- +goose Up

ALTER TABLE credentials DROP CONSTRAINT credentials_kind_check;
ALTER TABLE credentials ADD CONSTRAINT credentials_kind_check
    CHECK (kind IN ('login', 'licence_key', 'wifi_key', 'bmc', 'other', 'ssh_key', 'ssh_host_key', 'ca_backup'));

ALTER TABLE credential_secrets DROP CONSTRAINT credential_secrets_ciphertext_check;
ALTER TABLE credential_secrets ADD CONSTRAINT credential_secrets_ciphertext_check
    CHECK (octet_length(ciphertext) BETWEEN 17 AND 8208);

-- +goose Down

SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM credentials WHERE kind IN ('ssh_key', 'ssh_host_key', 'ca_backup');
ALTER TABLE credential_secrets DROP CONSTRAINT credential_secrets_ciphertext_check;
ALTER TABLE credential_secrets ADD CONSTRAINT credential_secrets_ciphertext_check
    CHECK (octet_length(ciphertext) BETWEEN 17 AND 1100);
ALTER TABLE credentials DROP CONSTRAINT credentials_kind_check;
ALTER TABLE credentials ADD CONSTRAINT credentials_kind_check CHECK (kind IN ('login', 'licence_key', 'wifi_key', 'bmc', 'other'));

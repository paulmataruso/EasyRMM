-- Hyper-V console with no typed account (ADR-0104, amendment): a session may be opened with a temporary account that the host's
-- agent makes and removes. The session row records only how it was opened ('temporary'); the account's name goes in the audit
-- row and its password is never stored anywhere. The integrator renumbers this file.

-- +goose Up
ALTER TABLE hyperv_relay_sessions DROP CONSTRAINT IF EXISTS hyperv_relay_sessions_credential_mode_check;
ALTER TABLE hyperv_relay_sessions ADD CONSTRAINT hyperv_relay_sessions_credential_mode_check
    CHECK (credential_mode IN ('typed', 'saved', 'temporary'));

-- +goose Down
UPDATE hyperv_relay_sessions SET credential_mode = 'typed' WHERE credential_mode = 'temporary';
ALTER TABLE hyperv_relay_sessions DROP CONSTRAINT IF EXISTS hyperv_relay_sessions_credential_mode_check;
ALTER TABLE hyperv_relay_sessions ADD CONSTRAINT hyperv_relay_sessions_credential_mode_check
    CHECK (credential_mode IN ('typed', 'saved'));

-- The Remote Desktop app front end (ADR-0107): a native session row carries a one-time gateway token's hash instead of a
-- browser ticket, device RDP sessions have no VM, and the organization gets three switches. The integrator renumbers this file.

-- +goose Up

-- Device RDP (an installed Windows device's own Remote Desktop listener) is a third kind and a third purpose. Its row names
-- no VM, so vm_id may be empty for it and only for it.
ALTER TABLE hyperv_relay_sessions DROP CONSTRAINT hyperv_relay_sessions_kind_check;
ALTER TABLE hyperv_relay_sessions DROP CONSTRAINT hyperv_relay_sessions_purpose_check;
ALTER TABLE hyperv_relay_sessions DROP CONSTRAINT hyperv_relay_sessions_check2;
ALTER TABLE hyperv_relay_sessions DROP CONSTRAINT hyperv_relay_sessions_check3;
ALTER TABLE hyperv_relay_sessions ALTER COLUMN vm_id DROP NOT NULL;
ALTER TABLE hyperv_relay_sessions
    ADD CONSTRAINT hyperv_relay_sessions_kind_check CHECK (kind IN ('console', 'guest_rdp', 'device_rdp')),
    ADD CONSTRAINT hyperv_relay_sessions_purpose_check CHECK (purpose IN ('console', 'guest_rdp', 'device_rdp')),
    ADD CONSTRAINT hyperv_relay_sessions_purpose_kind CHECK (purpose = kind),
    ADD CONSTRAINT hyperv_relay_sessions_vm_kind CHECK ((kind = 'device_rdp') = (vm_id IS NULL)),
    ADD CONSTRAINT hyperv_relay_sessions_guest_kind CHECK (kind = 'guest_rdp' OR (guest_address IS NULL AND guest_port IS NULL));

-- Which front end opened the session, and the gateway's part of it. Only the token's hash is kept, and it becomes NULL when
-- the token is redeemed. A native row has no browser ticket. No reconnect columns: version 1 is single use.
ALTER TABLE hyperv_relay_sessions
    ADD COLUMN front               text NOT NULL DEFAULT 'browser' CHECK (front IN ('browser', 'native')),
    ADD COLUMN gateway_token_hash  bytea,
    ADD COLUMN gateway_expires_at  timestamptz,
    ADD COLUMN gateway_redeemed_at timestamptz,
    ADD COLUMN agent_issued_at     timestamptz,
    ADD COLUMN download_address    text CHECK (download_address IS NULL OR char_length(download_address) <= 64),
    ADD COLUMN client_address      text CHECK (client_address IS NULL OR char_length(client_address) <= 64),
    ADD COLUMN address_mismatch    boolean NOT NULL DEFAULT false,
    ADD COLUMN client_name         text CHECK (client_name IS NULL OR char_length(client_name) <= 64),
    ADD COLUMN requested_name      text CHECK (requested_name IS NULL OR char_length(requested_name) <= 256),
    ADD COLUMN requested_port      integer CHECK (requested_port IS NULL OR requested_port BETWEEN 0 AND 65535),
    ADD CONSTRAINT hyperv_relay_sessions_front_ticket CHECK (front = 'browser' OR ticket_hash IS NULL),
    ADD CONSTRAINT hyperv_relay_sessions_gateway_token CHECK (gateway_token_hash IS NULL OR (front = 'native' AND gateway_expires_at IS NOT NULL));
CREATE UNIQUE INDEX hyperv_relay_sessions_gateway_token_idx ON hyperv_relay_sessions (gateway_token_hash) WHERE gateway_token_hash IS NOT NULL;

-- The organization's three choices for the Remote Desktop app (ADR-0107 section 9 and 10). A row exists once an administrator
-- changes one; no row means the defaults here.
ALTER TABLE rdp_org_settings
    ADD COLUMN native_enabled          boolean NOT NULL DEFAULT true,
    ADD COLUMN native_same_address     boolean NOT NULL DEFAULT false,
    ADD COLUMN native_console_password boolean NOT NULL DEFAULT true;

-- +goose Down
DELETE FROM hyperv_relay_sessions WHERE kind = 'device_rdp' OR front = 'native';
ALTER TABLE rdp_org_settings DROP COLUMN native_console_password, DROP COLUMN native_same_address, DROP COLUMN native_enabled;
DROP INDEX IF EXISTS hyperv_relay_sessions_gateway_token_idx;
ALTER TABLE hyperv_relay_sessions
    DROP CONSTRAINT hyperv_relay_sessions_gateway_token, DROP CONSTRAINT hyperv_relay_sessions_front_ticket,
    DROP COLUMN requested_port, DROP COLUMN requested_name, DROP COLUMN client_name, DROP COLUMN address_mismatch,
    DROP COLUMN client_address, DROP COLUMN download_address, DROP COLUMN agent_issued_at, DROP COLUMN gateway_redeemed_at,
    DROP COLUMN gateway_expires_at, DROP COLUMN gateway_token_hash, DROP COLUMN front;
ALTER TABLE hyperv_relay_sessions
    DROP CONSTRAINT hyperv_relay_sessions_guest_kind, DROP CONSTRAINT hyperv_relay_sessions_vm_kind,
    DROP CONSTRAINT hyperv_relay_sessions_purpose_kind, DROP CONSTRAINT hyperv_relay_sessions_purpose_check,
    DROP CONSTRAINT hyperv_relay_sessions_kind_check;
ALTER TABLE hyperv_relay_sessions ALTER COLUMN vm_id SET NOT NULL;
ALTER TABLE hyperv_relay_sessions
    ADD CONSTRAINT hyperv_relay_sessions_kind_check CHECK (kind IN ('console', 'guest_rdp')),
    ADD CONSTRAINT hyperv_relay_sessions_purpose_check CHECK (purpose IN ('console', 'guest_rdp')),
    ADD CONSTRAINT hyperv_relay_sessions_check2 CHECK ((kind = 'console') = (purpose = 'console')),
    ADD CONSTRAINT hyperv_relay_sessions_check3 CHECK (kind = 'guest_rdp' OR (guest_address IS NULL AND guest_port IS NULL));

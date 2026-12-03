-- The certificate authority the EasyPatch agent on a device holds for its
-- connection to the patching engine (ADR-0057, the replacement of EasyRMM's own
-- authority), as the EasyRMM agent reports it: the SHA-256 fingerprint in
-- lowercase hex, or 'none' when it holds none. NULL: no report, or no EasyPatch
-- agent. The EasyRMM agent gives the EasyPatch agent the new authority by
-- itself once the server serves it; the console counts the devices by it.

-- +goose Up
ALTER TABLE devices
    ADD COLUMN patch_agent_authority text
        CHECK (patch_agent_authority IS NULL OR patch_agent_authority = 'none' OR patch_agent_authority ~ '^[0-9a-f]{64}$');

-- +goose Down
ALTER TABLE devices
    DROP COLUMN IF EXISTS patch_agent_authority;

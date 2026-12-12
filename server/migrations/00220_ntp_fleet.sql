-- NTP and time zone across a fleet (ADR-0086, amendment 1).
--
-- ntp_policies: what an organization, site, group or device wants for its clock; the most specific enabled one covers
-- a device. ntp_device_state: what a Linux computer reported (Windows ones report through windows_module_snapshots), and
-- the bookkeeping of the server's attempts to bring a computer to its policy. device_clock_skew: the server's record of
-- the signed requests it refused with clock_skew, per device. The job kind linux_ntp reads and sets the time of a Linux
-- computer.

-- +goose Up
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs DROP CONSTRAINT jobs_native_kind;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change', 'software_search', 'winutil', 'packet_capture', 'linux_ntp')),
    ADD CONSTRAINT jobs_native_kind CHECK ((kind IN ('linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change', 'winutil', 'packet_capture', 'linux_ntp')) = (native IS NOT NULL));

CREATE TABLE ntp_policies (
    id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    scope            text NOT NULL CHECK (scope IN ('organization', 'site', 'group', 'device')),
    organization_id  uuid NOT NULL REFERENCES organizations (id) ON DELETE CASCADE,
    site_id          uuid,
    group_id         uuid REFERENCES device_groups (id) ON DELETE CASCADE,
    device_id        uuid REFERENCES devices (id) ON DELETE CASCADE,
    -- Space-separated host names or addresses; empty leaves the source alone.
    ntp_servers      text NOT NULL DEFAULT '' CHECK (length(ntp_servers) <= 500),
    -- Windows time zone ID and Linux (IANA) name; empty leaves the zone alone.
    windows_timezone text NOT NULL DEFAULT '' CHECK (length(windows_timezone) <= 128),
    linux_timezone   text NOT NULL DEFAULT '' CHECK (length(linux_timezone) <= 128),
    -- The operator confirmed a manual source on domain members and domain controllers (NT5DS hierarchy).
    allow_domain     boolean NOT NULL DEFAULT false,
    enabled          boolean NOT NULL DEFAULT true,
    updated_by       text NOT NULL DEFAULT '',
    created_at       timestamptz NOT NULL DEFAULT now(),
    updated_at       timestamptz NOT NULL DEFAULT now(),
    CHECK (ntp_servers <> '' OR windows_timezone <> '' OR linux_timezone <> ''),
    CHECK ((scope = 'organization') = (site_id IS NULL)),
    CHECK ((scope = 'group') = (group_id IS NOT NULL)),
    CHECK ((scope = 'device') = (device_id IS NOT NULL))
);
-- One policy per scope target.
CREATE UNIQUE INDEX ntp_policies_target_key ON ntp_policies
    (organization_id, scope, coalesce(site_id, '00000000-0000-0000-0000-000000000000'),
     coalesce(group_id, '00000000-0000-0000-0000-000000000000'), coalesce(device_id, '00000000-0000-0000-0000-000000000000'));

CREATE TABLE ntp_device_state (
    device_id       uuid PRIMARY KEY REFERENCES devices (id) ON DELETE CASCADE,
    -- A Linux computer's last report (see linuxntp.Status); null for a Windows one.
    linux_data      jsonb,
    linux_taken_at  timestamptz,
    -- The server's attempts to bring the computer to its policy: how many in a row have not worked, and the last one.
    apply_attempts  integer NOT NULL DEFAULT 0,
    last_apply_at   timestamptz,
    last_apply_note text NOT NULL DEFAULT '' CHECK (length(last_apply_note) <= 500)
);

CREATE TABLE device_clock_skew (
    device_id         uuid PRIMARY KEY REFERENCES devices (id) ON DELETE CASCADE,
    refusals          bigint NOT NULL CHECK (refusals >= 1),
    first_at          timestamptz NOT NULL,
    last_at           timestamptz NOT NULL,
    -- The device's clock minus the server's, in seconds, as of the last refusal: positive is ahead.
    last_skew_seconds integer NOT NULL
);

ALTER TABLE ntp_policies ENABLE ROW LEVEL SECURITY;
ALTER TABLE ntp_policies FORCE ROW LEVEL SECURITY;
-- Whoever sees a site of the organization may read its policies: the policy that covers a computer is the most specific one,
-- whatever level it was set at. The service lists only the ones a caller may see (ListPolicies).
CREATE POLICY ntp_policies_read ON ntp_policies FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM sites st WHERE st.organization_id = ntp_policies.organization_id));
CREATE POLICY ntp_policies_write ON ntp_policies FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
ALTER TABLE ntp_device_state ENABLE ROW LEVEL SECURITY;
ALTER TABLE ntp_device_state FORCE ROW LEVEL SECURITY;
CREATE POLICY ntp_device_state_read ON ntp_device_state FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
CREATE POLICY ntp_device_state_write ON ntp_device_state FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
ALTER TABLE device_clock_skew ENABLE ROW LEVEL SECURITY;
ALTER TABLE device_clock_skew FORCE ROW LEVEL SECURITY;
CREATE POLICY device_clock_skew_read ON device_clock_skew FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
CREATE POLICY device_clock_skew_write ON device_clock_skew FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON ntp_policies, ntp_device_state, device_clock_skew TO easyrmm_app;

-- The server's own alert: one open "clock is wrong" alert per computer. It belongs to no policy.
CREATE UNIQUE INDEX alerts_clock_skew_key ON alerts (device_id, subject)
    WHERE kind = 'clock_skew' AND status <> 'resolved';

-- +goose Down
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM alerts WHERE kind = 'clock_skew';
DROP INDEX alerts_clock_skew_key;
DROP TABLE device_clock_skew;
DROP TABLE ntp_device_state;
DROP TABLE ntp_policies;
DELETE FROM jobs WHERE kind = 'linux_ntp';
ALTER TABLE jobs DROP CONSTRAINT jobs_native_kind;
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change', 'software_search', 'winutil', 'packet_capture')),
    ADD CONSTRAINT jobs_native_kind CHECK ((kind IN ('linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change', 'winutil', 'packet_capture')) = (native IS NOT NULL));

-- Packet capture (ADR-0107): a capture a person starts on a computer, its file on the server, and the interface list the agent
-- reported. The capture itself is a native job of the new kind packet_capture (the agent runs tcpdump or pktmon). A capture holds
-- credentials and personal data, so it has an expiry and every state change is audited by the service. The integrator renumbers
-- this file; the job kind lists below are 00201's and 00206's with packet_capture added.

-- +goose Up
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs DROP CONSTRAINT jobs_native_kind;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change', 'software_search', 'packet_capture')),
    ADD CONSTRAINT jobs_native_kind CHECK ((kind IN ('linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change', 'packet_capture')) = (native IS NOT NULL));

CREATE TABLE packet_captures (
    id               uuid PRIMARY KEY,
    device_id        uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    interface_id     text NOT NULL CHECK (length(interface_id) <= 64),
    interface_name   text NOT NULL CHECK (length(interface_name) <= 200),
    -- The filter as the person gave it, for display: the simple fields as a short text, or the raw filter.
    filter_text      text NOT NULL DEFAULT '' CHECK (length(filter_text) <= 1100),
    duration_seconds integer NOT NULL CHECK (duration_seconds BETWEEN 5 AND 3600),
    max_bytes        bigint NOT NULL CHECK (max_bytes BETWEEN 1048576 AND 1073741824),
    snap_len         integer NOT NULL CHECK (snap_len BETWEEN 0 AND 262144),
    state            text NOT NULL CHECK (state IN ('running', 'stopping', 'uploading', 'ready', 'failed')),
    error            text NOT NULL DEFAULT '' CHECK (length(error) <= 2000),
    -- Bytes of the file the server holds, and, when ready, the file's size, SHA-256 and packet count.
    received_bytes   bigint NOT NULL DEFAULT 0,
    size_bytes       bigint,
    sha256           text,
    packets          bigint,
    ended_by         text NOT NULL DEFAULT '' CHECK (ended_by IN ('', 'duration', 'size', 'stopped')),
    job_id           uuid,
    created_by       uuid,
    created_by_label text NOT NULL DEFAULT '',
    created_at       timestamptz NOT NULL,
    finished_at      timestamptz,
    expires_at       timestamptz NOT NULL
);
CREATE INDEX packet_captures_device_idx ON packet_captures (device_id, created_at DESC);
CREATE INDEX packet_captures_expiry_idx ON packet_captures (expires_at);
-- One capture at a time on a computer.
CREATE UNIQUE INDEX packet_captures_one_active_idx ON packet_captures (device_id) WHERE state IN ('running', 'stopping', 'uploading');

ALTER TABLE packet_captures ENABLE ROW LEVEL SECURITY;
ALTER TABLE packet_captures FORCE ROW LEVEL SECURITY;
CREATE POLICY packet_captures_read ON packet_captures FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
CREATE POLICY packet_captures_write ON packet_captures FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON packet_captures TO easyrmm_app;

-- What the agent last said a capture can use: the tool and its interfaces.
CREATE TABLE packet_capture_interfaces (
    device_id  uuid PRIMARY KEY REFERENCES devices (id) ON DELETE CASCADE,
    tool       text NOT NULL CHECK (tool IN ('tcpdump', 'pktmon')),
    present    boolean NOT NULL,
    interfaces jsonb NOT NULL,
    updated_at timestamptz NOT NULL
);
ALTER TABLE packet_capture_interfaces ENABLE ROW LEVEL SECURITY;
ALTER TABLE packet_capture_interfaces FORCE ROW LEVEL SECURITY;
CREATE POLICY packet_capture_interfaces_read ON packet_capture_interfaces FOR SELECT
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM devices d WHERE d.id = device_id));
CREATE POLICY packet_capture_interfaces_write ON packet_capture_interfaces FOR ALL
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
GRANT SELECT, INSERT, UPDATE, DELETE ON packet_capture_interfaces TO easyrmm_app;

-- +goose Down
DROP TABLE packet_capture_interfaces;
DROP TABLE packet_captures;
-- The tables force row level security; the delete must see every organization's rows.
SELECT set_config('easyrmm.scope_all', 'on', true);
DELETE FROM jobs WHERE kind = 'packet_capture';
ALTER TABLE jobs DROP CONSTRAINT jobs_native_kind;
ALTER TABLE jobs DROP CONSTRAINT jobs_kind_check;
ALTER TABLE jobs
    ADD CONSTRAINT jobs_kind_check CHECK (kind IN ('script', 'software', 'hardening', 'winmod', 'registry_query', 'registry_change', 'eventlog_query', 'eventlog_manage', 'maintenance', 'linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change', 'software_search')),
    ADD CONSTRAINT jobs_native_kind CHECK ((kind IN ('linux_firewall', 'disk_selftest', 'agent_restart', 'linux_ssh', 'windows_firewall', 'windows_change')) = (native IS NOT NULL));

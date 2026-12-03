-- Syslog destinations (ADR-0060, "Forwarding"): one list, replacing the single
-- audit_forwarding row of ADR-0023. Each destination has a name, where it is,
-- and what it carries: the audit log, device logs, or both. The row of
-- audit_forwarding becomes the first destination, carrying the audit log,
-- with its position. A destination may belong to an organization (slice 10,
-- "Organizations' own destinations"); those without an organization are the
-- platform's, for super administrators.
--
-- Positions: the audit log's (last_id, drain_until) as before, and the device
-- logs' (logs_pos_xid, logs_pos_id: the last block sent, ordered by the
-- transaction that stored it and its id; or the horizon a destination without
-- a position started at), with the identity of the log store they were made
-- against, kept here, beside the main database's data, so that a rollback of
-- the log store does not move them.

-- +goose Up

CREATE TABLE syslog_destinations (
    id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id    uuid REFERENCES organizations (id) ON DELETE CASCADE,
    name               text NOT NULL CHECK (length(name) BETWEEN 1 AND 80),
    enabled            boolean NOT NULL DEFAULT false,
    transport          text NOT NULL CHECK (transport IN ('udp', 'tcp', 'tls', 'relp', 'relps')),
    host               text NOT NULL CHECK (length(host) BETWEEN 1 AND 253),
    port               integer NOT NULL CHECK (port BETWEEN 1 AND 65535),
    -- The audit log's facility: 4 auth, 10 authpriv, 13 log audit, 16-23 local0-7.
    facility           smallint NOT NULL DEFAULT 13 CHECK (facility IN (4, 10, 13, 16, 17, 18, 19, 20, 21, 22, 23)),
    ca_cert            text NOT NULL DEFAULT '' CHECK (length(ca_cert) <= 65536),
    client_cert        text NOT NULL DEFAULT '' CHECK (length(client_cert) <= 65536),
    client_key_sealed  text NOT NULL DEFAULT '',
    carries_audit      boolean NOT NULL DEFAULT false,
    carries_logs       boolean NOT NULL DEFAULT false,
    -- Device logs: all organizations or a list, all sources or a list, a
    -- facility (local0 by default), and whether sensitive fields go.
    log_organizations  uuid[] NOT NULL DEFAULT '{}',
    log_sources        text[] NOT NULL DEFAULT '{}',
    log_facility       smallint NOT NULL DEFAULT 16 CHECK (log_facility IN (4, 10, 13, 16, 17, 18, 19, 20, 21, 22, 23)),
    log_sensitive      boolean NOT NULL DEFAULT true,
    -- An organization's own destination on a private address needs a super
    -- administrator's approval (ADR-0053's organization policy).
    private_approved   boolean NOT NULL DEFAULT false,
    -- The audit log: the last record handed to the collector, and, once
    -- forwarding is turned off, the last one it still delivers.
    last_id            bigint NOT NULL DEFAULT 0 CHECK (last_id >= 0),
    drain_until        bigint NOT NULL DEFAULT 0 CHECK (drain_until >= 0),
    -- Device logs: the position, and the log store it was made against.
    logs_pos_kind      text NOT NULL DEFAULT '' CHECK (logs_pos_kind IN ('', 'block', 'horizon')),
    logs_pos_xid       bigint NOT NULL DEFAULT 0 CHECK (logs_pos_xid >= 0),
    logs_pos_id        bigint NOT NULL DEFAULT 0 CHECK (logs_pos_id >= 0),
    logs_store         text NOT NULL DEFAULT '',
    logs_since         timestamptz,
    -- Events a destination missed that the store no longer holds, and when.
    logs_gap_events    bigint NOT NULL DEFAULT 0 CHECK (logs_gap_events >= 0),
    logs_gap_at        timestamptz,
    last_sent_at       timestamptz,
    logs_last_sent_at  timestamptz,
    last_error         text NOT NULL DEFAULT '' CHECK (length(last_error) <= 1000),
    last_error_at      timestamptz,
    -- Since when delivery has failed without a success; 15 minutes of it
    -- raises the alert.
    failing_since      timestamptz,
    failing_alerted    boolean NOT NULL DEFAULT false,
    created_at         timestamptz NOT NULL DEFAULT now(),
    updated_at         timestamptz NOT NULL DEFAULT now(),
    updated_by         uuid REFERENCES users (id) ON DELETE SET NULL,
    CHECK (carries_audit OR carries_logs),
    CHECK ((client_cert = '') = (client_key_sealed = '')),
    CHECK (transport IN ('tls', 'relps') OR (ca_cert = '' AND client_cert = '')),
    -- UDP is for the audit log only: a device log event can be larger than a datagram.
    CHECK (transport <> 'udp' OR NOT carries_logs)
);
CREATE UNIQUE INDEX syslog_destinations_name ON syslog_destinations (organization_id, name) NULLS NOT DISTINCT;
CREATE INDEX syslog_destinations_org ON syslog_destinations (organization_id);

-- Only system-scope transactions see or change a row: the service decides who
-- may see which, as it does for the one row before.
ALTER TABLE syslog_destinations ENABLE ROW LEVEL SECURITY;
ALTER TABLE syslog_destinations FORCE ROW LEVEL SECURITY;
CREATE POLICY syslog_destinations_system ON syslog_destinations TO easyrmm_app
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
CREATE POLICY syslog_destinations_owner ON syslog_destinations TO easyrmm_owner USING (true) WITH CHECK (true);
GRANT SELECT, INSERT, UPDATE, DELETE ON syslog_destinations TO easyrmm_app;

-- The first destination is the one audit_forwarding held.
INSERT INTO syslog_destinations (name, enabled, transport, host, port, facility, ca_cert, client_cert, client_key_sealed,
        carries_audit, last_id, drain_until, last_sent_at, last_error, last_error_at, updated_at, updated_by)
    SELECT 'Audit log', enabled, transport, host, port, facility, ca_cert, client_cert, client_key_sealed,
        true, last_id, drain_until, last_sent_at, last_error, last_error_at, updated_at, updated_by
    FROM audit_forwarding;

-- While a destination carrying the audit log is on (or delivering its last
-- records after being turned off), retention keeps the records the slowest of
-- them has not received yet.
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION easyrmm_purge_audit(older_than interval) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public, pg_temp AS $$
DECLARE
    removed bigint;
    keep_after bigint;
BEGIN
    IF older_than < interval '30 days' THEN
        RAISE EXCEPTION 'audit retention must be at least 30 days';
    END IF;
    SELECT min(last_id) INTO keep_after FROM public.syslog_destinations
        WHERE carries_audit AND (enabled OR last_id < drain_until);
    DELETE FROM public.audit_log
    WHERE occurred_at < now() - older_than AND (keep_after IS NULL OR id <= keep_after);
    GET DIAGNOSTICS removed = ROW_COUNT;
    RETURN removed;
END
$$;
-- +goose StatementEnd

DROP TABLE audit_forwarding;

-- +goose Down
-- Back to the single row: the first destination of the platform that carries the
-- audit log (RELP is not known to the old table: it becomes the same transport
-- without it). Destinations that carry device logs only are not kept.

CREATE TABLE audit_forwarding (
    id                 boolean PRIMARY KEY DEFAULT true CHECK (id),
    enabled            boolean NOT NULL DEFAULT false,
    transport          text NOT NULL CHECK (transport IN ('udp', 'tcp', 'tls')),
    host               text NOT NULL CHECK (length(host) BETWEEN 1 AND 253),
    port               integer NOT NULL CHECK (port BETWEEN 1 AND 65535),
    facility           smallint NOT NULL DEFAULT 13 CHECK (facility IN (4, 10, 13, 16, 17, 18, 19, 20, 21, 22, 23)),
    ca_cert            text NOT NULL DEFAULT '' CHECK (length(ca_cert) <= 65536),
    client_cert        text NOT NULL DEFAULT '' CHECK (length(client_cert) <= 65536),
    client_key_sealed  text NOT NULL DEFAULT '',
    last_id            bigint NOT NULL DEFAULT 0 CHECK (last_id >= 0),
    drain_until        bigint NOT NULL DEFAULT 0 CHECK (drain_until >= 0),
    last_sent_at       timestamptz,
    last_error         text NOT NULL DEFAULT '' CHECK (length(last_error) <= 1000),
    last_error_at      timestamptz,
    updated_at         timestamptz NOT NULL DEFAULT now(),
    updated_by         uuid REFERENCES users (id) ON DELETE SET NULL,
    CHECK ((client_cert = '') = (client_key_sealed = '')),
    CHECK (transport = 'tls' OR (ca_cert = '' AND client_cert = ''))
);
ALTER TABLE audit_forwarding ENABLE ROW LEVEL SECURITY;
ALTER TABLE audit_forwarding FORCE ROW LEVEL SECURITY;
CREATE POLICY audit_forwarding_system ON audit_forwarding TO easyrmm_app
    USING (easyrmm_scope_all()) WITH CHECK (easyrmm_scope_all());
CREATE POLICY audit_forwarding_owner ON audit_forwarding TO easyrmm_owner USING (true) WITH CHECK (true);
GRANT SELECT, INSERT, UPDATE ON audit_forwarding TO easyrmm_app;

INSERT INTO audit_forwarding (enabled, transport, host, port, facility, ca_cert, client_cert, client_key_sealed,
        last_id, drain_until, last_sent_at, last_error, last_error_at, updated_at, updated_by)
    SELECT enabled, CASE transport WHEN 'relp' THEN 'tcp' WHEN 'relps' THEN 'tls' ELSE transport END, host, port, facility,
        ca_cert, client_cert, client_key_sealed, last_id, drain_until, last_sent_at, last_error, last_error_at, updated_at, updated_by
    FROM syslog_destinations WHERE organization_id IS NULL AND carries_audit ORDER BY created_at, id LIMIT 1;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION easyrmm_purge_audit(older_than interval) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, public AS $$
DECLARE
    removed bigint;
    keep_after bigint;
BEGIN
    IF older_than < interval '30 days' THEN
        RAISE EXCEPTION 'audit retention must be at least 30 days';
    END IF;
    SELECT last_id INTO keep_after FROM public.audit_forwarding WHERE enabled OR last_id < drain_until;
    DELETE FROM public.audit_log
    WHERE occurred_at < now() - older_than AND (keep_after IS NULL OR id <= keep_after);
    GET DIAGNOSTICS removed = ROW_COUNT;
    RETURN removed;
END
$$;
-- +goose StatementEnd

DROP TABLE syslog_destinations;

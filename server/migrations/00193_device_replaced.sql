-- +goose Up
-- A computer enrolled again leaves its older record behind (ADR-0050,
-- amendment "decided in review"). When two enrolled records report the same
-- MeshAgent node, the older one is marked replaced: it never counts as
-- online, and the console says which enrollment replaced it.
-- replaced_at is the mark; replaced_by_device_id names the newer record while
-- it exists.
ALTER TABLE devices
    ADD COLUMN replaced_at timestamptz,
    ADD COLUMN replaced_by_device_id uuid REFERENCES devices (id) ON DELETE SET NULL;

-- A replaced record is never online, whatever its old process reports.
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION easyrmm_device_online_until() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.replaced_at IS NOT NULL THEN
        NEW.agent_online_until := NULL;
        RETURN NEW;
    END IF;
    IF NEW.agent_last_seen_at IS NULL THEN
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF NEW.agent_last_seen_at IS NOT DISTINCT FROM OLD.agent_last_seen_at
           OR NEW.agent_online_until IS DISTINCT FROM OLD.agent_online_until THEN
            RETURN NEW;
        END IF;
    END IF;
    NEW.agent_online_until := NEW.agent_last_seen_at + make_interval(secs => 3 * NEW.agent_heartbeat_seconds);
    RETURN NEW;
END
$$;
-- +goose StatementEnd

-- +goose Down
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION easyrmm_device_online_until() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.agent_last_seen_at IS NULL THEN
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE' THEN
        IF NEW.agent_last_seen_at IS NOT DISTINCT FROM OLD.agent_last_seen_at
           OR NEW.agent_online_until IS DISTINCT FROM OLD.agent_online_until THEN
            RETURN NEW;
        END IF;
    END IF;
    NEW.agent_online_until := NEW.agent_last_seen_at + make_interval(secs => 3 * NEW.agent_heartbeat_seconds);
    RETURN NEW;
END
$$;
-- +goose StatementEnd
ALTER TABLE devices DROP COLUMN replaced_by_device_id, DROP COLUMN replaced_at;

-- Network documentation (ADR-0066, slice 5): VLANs, subnets and address
-- assignments at a site, and the built-in fields of an internet connection.
-- Read with doc.view and written with doc.manage at the site, which the
-- server checks; row-level security keeps each organization's rows to it and
-- site-scoped people to their sites' rows. The addresses of managed devices
-- are read from their inventory, never copied here.

-- +goose Up

-- Composite keys so that a link names its organization (and site) and the
-- database refuses a row of another organization whatever the server asks.
ALTER TABLE assets ADD CONSTRAINT assets_org_id_key UNIQUE (organization_id, id);

CREATE TABLE network_vlans (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    vlan_number     integer NOT NULL CHECK (vlan_number BETWEEN 1 AND 4094),
    name            text NOT NULL CHECK (length(name) BETWEEN 1 AND 200),
    notes           text NOT NULL DEFAULT '' CHECK (length(notes) <= 4000),
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    UNIQUE (site_id, vlan_number),
    UNIQUE (organization_id, site_id, id),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE
);
CREATE INDEX network_vlans_org_idx ON network_vlans (organization_id);
CREATE TRIGGER network_vlans_touch BEFORE UPDATE ON network_vlans
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

CREATE TABLE network_subnets (
    id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id      uuid NOT NULL,
    site_id              uuid NOT NULL,
    cidr                 cidr NOT NULL,
    name                 text NOT NULL DEFAULT '' CHECK (length(name) <= 200),
    vlan_id              uuid,
    gateway              inet,
    dns_servers          inet[] NOT NULL DEFAULT '{}' CHECK (cardinality(dns_servers) <= 8),
    addressing           text NOT NULL DEFAULT 'static' CHECK (addressing IN ('static', 'dhcp')),
    dhcp_range_start     inet,
    dhcp_range_end       inet,
    dhcp_server_asset_id uuid,
    dhcp_server_note     text NOT NULL DEFAULT '' CHECK (length(dhcp_server_note) <= 200),
    notes                text NOT NULL DEFAULT '' CHECK (length(notes) <= 4000),
    created_at           timestamptz NOT NULL DEFAULT now(),
    updated_at           timestamptz NOT NULL DEFAULT now(),
    UNIQUE (site_id, cidr),
    UNIQUE (organization_id, site_id, id),
    CHECK (gateway IS NULL OR family(gateway) = family(cidr)),
    CHECK (dhcp_range_start IS NULL OR family(dhcp_range_start) = family(cidr)),
    CHECK (dhcp_range_end IS NULL OR family(dhcp_range_end) = family(cidr)),
    CHECK ((dhcp_range_start IS NULL) = (dhcp_range_end IS NULL)),
    CHECK (addressing = 'dhcp' OR (dhcp_range_start IS NULL AND dhcp_server_asset_id IS NULL AND dhcp_server_note = '')),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE,
    FOREIGN KEY (organization_id, site_id, vlan_id) REFERENCES network_vlans (organization_id, site_id, id) ON DELETE SET NULL (vlan_id),
    FOREIGN KEY (organization_id, dhcp_server_asset_id) REFERENCES assets (organization_id, id) ON DELETE SET NULL (dhcp_server_asset_id)
);
CREATE INDEX network_subnets_org_idx ON network_subnets (organization_id);
CREATE TRIGGER network_subnets_touch BEFORE UPDATE ON network_subnets
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

CREATE TABLE ip_assignments (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    subnet_id       uuid NOT NULL,
    address         inet NOT NULL CHECK (masklen(address) = CASE family(address) WHEN 4 THEN 32 ELSE 128 END),
    kind            text NOT NULL DEFAULT 'static' CHECK (kind IN ('static', 'reserved')),
    asset_id        uuid,
    description     text NOT NULL DEFAULT '' CHECK (length(description) <= 200),
    notes           text NOT NULL DEFAULT '' CHECK (length(notes) <= 2000),
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    UNIQUE (subnet_id, address),
    FOREIGN KEY (organization_id, site_id, subnet_id) REFERENCES network_subnets (organization_id, site_id, id) ON DELETE CASCADE,
    FOREIGN KEY (organization_id, asset_id) REFERENCES assets (organization_id, id) ON DELETE SET NULL (asset_id)
);
CREATE INDEX ip_assignments_org_idx ON ip_assignments (organization_id);
CREATE INDEX ip_assignments_asset_idx ON ip_assignments (asset_id) WHERE asset_id IS NOT NULL;
CREATE TRIGGER ip_assignments_touch BEFORE UPDATE ON ip_assignments
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

-- An address belongs to its subnet's range, however it was written.
-- +goose StatementBegin
CREATE FUNCTION ip_assignments_in_subnet() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM network_subnets s WHERE s.id = NEW.subnet_id AND NEW.address <<= s.cidr) THEN
        RAISE EXCEPTION 'address % is not in the subnet', NEW.address USING ERRCODE = '23514', CONSTRAINT = 'ip_assignments_in_subnet';
    END IF;
    RETURN NEW;
END
$$;
-- +goose StatementEnd
CREATE TRIGGER ip_assignments_in_subnet BEFORE INSERT OR UPDATE OF address, subnet_id ON ip_assignments
    FOR EACH ROW EXECUTE FUNCTION ip_assignments_in_subnet();

-- The built-in fields of an asset of the kind internet_connection.
CREATE TABLE asset_internet_connections (
    asset_id            uuid PRIMARY KEY REFERENCES assets (id) ON DELETE CASCADE,
    organization_id     uuid NOT NULL,
    provider            text NOT NULL DEFAULT '' CHECK (length(provider) <= 200),
    circuit_id          text NOT NULL DEFAULT '' CHECK (length(circuit_id) <= 200),
    account_number      text NOT NULL DEFAULT '' CHECK (length(account_number) <= 200),
    bandwidth_down_kbps bigint CHECK (bandwidth_down_kbps IS NULL OR bandwidth_down_kbps >= 0),
    bandwidth_up_kbps   bigint CHECK (bandwidth_up_kbps IS NULL OR bandwidth_up_kbps >= 0),
    static_addresses    inet[] NOT NULL DEFAULT '{}' CHECK (cardinality(static_addresses) <= 32),
    contract_end        date,
    updated_at          timestamptz NOT NULL DEFAULT now(),
    FOREIGN KEY (organization_id, asset_id) REFERENCES assets (organization_id, id) ON DELETE CASCADE
);
CREATE TRIGGER asset_internet_connections_touch BEFORE UPDATE ON asset_internet_connections
    FOR EACH ROW EXECUTE FUNCTION easyrmm_touch_updated_at();

ALTER TABLE network_vlans ENABLE ROW LEVEL SECURITY;
ALTER TABLE network_vlans FORCE ROW LEVEL SECURITY;
CREATE POLICY network_vlans_tenant ON network_vlans
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')) OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')) OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')));

ALTER TABLE network_subnets ENABLE ROW LEVEL SECURITY;
ALTER TABLE network_subnets FORCE ROW LEVEL SECURITY;
CREATE POLICY network_subnets_tenant ON network_subnets
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')) OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')) OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')));

ALTER TABLE ip_assignments ENABLE ROW LEVEL SECURITY;
ALTER TABLE ip_assignments FORCE ROW LEVEL SECURITY;
CREATE POLICY ip_assignments_tenant ON ip_assignments
    USING (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')) OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')))
    WITH CHECK (easyrmm_scope_all() OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs')) OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites')));

-- A connection's fields are visible and writable where its asset is.
ALTER TABLE asset_internet_connections ENABLE ROW LEVEL SECURITY;
ALTER TABLE asset_internet_connections FORCE ROW LEVEL SECURITY;
CREATE POLICY asset_internet_connections_tenant ON asset_internet_connections
    USING (easyrmm_scope_all() OR EXISTS (SELECT 1 FROM assets a WHERE a.id = asset_id))
    WITH CHECK (easyrmm_scope_all() OR EXISTS (
        SELECT 1 FROM assets a WHERE a.id = asset_id AND a.organization_id = asset_internet_connections.organization_id));

GRANT SELECT, INSERT, UPDATE, DELETE ON network_vlans, network_subnets, ip_assignments, asset_internet_connections TO easyrmm_app;

-- +goose Down
DROP TABLE asset_internet_connections;
DROP TABLE ip_assignments;
DROP FUNCTION ip_assignments_in_subnet();
DROP TABLE network_subnets;
DROP TABLE network_vlans;
ALTER TABLE assets DROP CONSTRAINT assets_org_id_key;

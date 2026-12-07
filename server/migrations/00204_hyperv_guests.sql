-- Hyper-V guest links (ADR-0099 section 7, WP-G): which EasyRMM computer a virtual machine on a host is. A link is always
-- proposed and a person decides it, never the server. The integrator renumbers this file.

-- +goose Up

-- One row per virtual machine a host has reported. The host's inventory and VM list results keep it (jobs.OnWinmodResult,
-- inside the result's transaction). seen_at is rewritten at most once an hour; a row unseen for seven days is removed when
-- the host next reports a whole inventory.
CREATE TABLE hyperv_guests (
    host_device_id  uuid NOT NULL REFERENCES devices (id) ON DELETE CASCADE,
    vm_id           text NOT NULL CHECK (vm_id ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'),
    organization_id uuid NOT NULL,
    site_id         uuid NOT NULL,
    vm_name         text NOT NULL DEFAULT '' CHECK (char_length(vm_name) <= 256),
    state           text NOT NULL DEFAULT '' CHECK (char_length(state) <= 64),
    bios_serial     text NOT NULL DEFAULT '' CHECK (char_length(bios_serial) <= 128),
    bios_guid       text NOT NULL DEFAULT '' CHECK (char_length(bios_guid) <= 64),
    -- Upper-case, no separators: 12 hexadecimal digits each.
    macs            text[] NOT NULL DEFAULT '{}',
    clustered       boolean NOT NULL DEFAULT false,
    -- The linked computer, or NULL. A linked computer is in the host's organization (decide checks it; the hook unlinks
    -- when the host moves to another one) and a deleted computer leaves the VM unlinked.
    guest_device_id uuid REFERENCES devices (id) ON DELETE SET NULL,
    link_state      text NOT NULL DEFAULT 'none' CHECK (link_state IN ('none', 'proposed', 'linked', 'refused')),
    -- Where the link came from: 'operator' (a person chose Link), or the install flow's evidence; empty while not linked.
    link_basis      text NOT NULL DEFAULT '' CHECK (link_basis IN ('', 'operator', 'install_token_unconfirmed', 'install_token_confirmed')),
    -- Computers of the same organization that match the VM, and what matched ({"<device id>": ["serial", "mac"]}).
    candidates      uuid[] NOT NULL DEFAULT '{}',
    evidence        jsonb NOT NULL DEFAULT '{}',
    -- Computers a person said are not this VM: they are never proposed for it again.
    refused         uuid[] NOT NULL DEFAULT '{}',
    decided_by      uuid REFERENCES users (id) ON DELETE SET NULL,
    decided_at      timestamptz,
    seen_at         timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (host_device_id, vm_id),
    FOREIGN KEY (organization_id, site_id) REFERENCES sites (organization_id, id) ON DELETE CASCADE,
    CHECK (guest_device_id IS NULL OR guest_device_id <> host_device_id)
);
CREATE INDEX hyperv_guests_guest_idx ON hyperv_guests (guest_device_id) WHERE guest_device_id IS NOT NULL;
CREATE INDEX hyperv_guests_candidates_idx ON hyperv_guests USING gin (candidates) WHERE link_state = 'proposed';
-- A computer is one VM at most.
CREATE UNIQUE INDEX hyperv_guests_one_vm_idx ON hyperv_guests (guest_device_id) WHERE link_state = 'linked' AND guest_device_id IS NOT NULL;
CREATE INDEX hyperv_guests_org_idx ON hyperv_guests (organization_id, site_id);

-- Rows are seen by the organization or site they belong to, like the relay's sessions.
ALTER TABLE hyperv_guests ENABLE ROW LEVEL SECURITY;
ALTER TABLE hyperv_guests FORCE ROW LEVEL SECURITY;
CREATE POLICY hyperv_guests_tenant ON hyperv_guests
    USING (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    )
    WITH CHECK (
        easyrmm_scope_all()
        OR organization_id = ANY (easyrmm_scope_ids('easyrmm.scope_orgs'))
        OR site_id = ANY (easyrmm_scope_ids('easyrmm.scope_sites'))
    );
GRANT SELECT, INSERT, UPDATE, DELETE ON hyperv_guests TO easyrmm_app;

-- +goose Down
DROP TABLE IF EXISTS hyperv_guests;

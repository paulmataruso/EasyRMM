# feat/hyperv-guests: WP-G, Hyper-V guest links and the fleet tab

Base: origin/main (rc.27). Migration `97050_hyperv_guests.sql` (the integrator renumbers it).

## What was built

- **Table `hyperv_guests`** (primary key host device + VM ID), with RLS by organization or site, like `hyperv_relay_sessions`. It
  holds the VM's name, state, BIOS serial, GUID, normalised MACs, the candidates and what matched, the computers a person refused,
  the link state (`none`, `proposed`, `linked`, `refused`), where a link came from (`link_basis`), and who decided and when.
  A unique index makes a computer one VM at most.
- **Recording** (`server/internal/hyperv/guests.go`, `guestsstore.go`): `Guests.Record` runs in the transaction of a successful
  `hyperv.inventory` or `hyperv.vm_list` result (wired in `app.go` inside the existing Hyper-V result hook).
  - It matches the VM's serial and MACs against `device_inventory` of computers in the same organization only.
  - A match is always a proposal. Nothing links by itself.
  - Placeholder serials ("None", "To Be Filled By O.E.M.", all zeros) never match.
  - MACs are upper-case without separators; the all-zero MAC is dropped.
  - `seen_at` is rewritten at most hourly, and a row is written only when something changed.
  - A whole, untruncated inventory removes rows of that host not seen for 7 days. A VM list or a truncated inventory removes nothing.
  - A link survives reports. It does not survive the host moving to another organization. A deleted computer leaves the VM unlinked
    at the next report.
- **Decide** (`Guests.Decide`): Link, Not this device (refuse) and Unlink. The computer must be a proposed candidate, visible to the
  person, in the VM's organization. Refused and unlinked computers are kept in `refused` and never proposed again for that VM.
  Each decision is audited on the host and on the computer (`hyperv.guest_link`, `hyperv.guest_refuse`, `hyperv.guest_unlink`).
- **Reads**: `ForHost`, `ForGuest` (the VM a computer is, and proposals naming it) and `ForOrganization` (with an optional site).
  A computer the viewer cannot see (scope, `device.view`, development scope) is left out: a link to it shows as no link, and an
  unseen candidate is not listed.
- **API** (`hypervapi/guests.go`):
  - `GET /api/v1/hyperv/hosts/{deviceId}/guests`
  - `POST /api/v1/hyperv/hosts/{deviceId}/vms/{vmId}/guest-link` with `{decision, guestDeviceId}`
  - `GET /api/v1/devices/{id}/hyperv/guest-link`
  - `GET /api/v1/organizations/{orgId}/hyperv/vms?siteId=`
- **`SQLGuests`** (relay) now reads the real table; its test uses the real migration, not a stand-in. It also matches the VM ID in
  either case (`vm_id = lower($2)`, the primary-key index).
- **Web**:
  - `hyperv/links/`: types and hooks, `GuestLinkDialog` (one dialog for every state of the link), the registry line "EasyRMM device…"
    and the device Overview rows.
  - An "EasyRMM device" column in the host's VM list and a row in the VM summary.
  - The "Virtual machines" tab for organizations and sites (`organizations/tabs/VirtualMachinesTab.tsx`), with the one `RowMenu`
    (right-click and the "…" button).

## Proven where

- Go unit tests: normalisation, parsing, `resolve` (always proposed, refused is not re-proposed, a new candidate, link survives,
  taken computers, host moved, deleted computer), hourly `seen_at`.
- Go integration tests against PostgreSQL 18.7 (a container named `hvguests-pg`, removed afterwards): record, same-organization
  matching (the other organization's computer with the same serial and MAC never matches), hourly `seen_at`, decide (permission,
  step-up, wrong organization, not a candidate), audit rows, visibility and RLS (reads and an insert from another organization's
  scope), purge, move, deleted computer, the API routes, and `SQLGuests`. One mutation (dropping the organization filter) made the
  matching test fail.
- Web: vitest for the tab (organization and site, empty, right-click menu, Link, Not this device, Unlink, no link item without
  `hyperv.manage`), the Overview rows and the list column. `tsc` and the impeccable detector are clean.
- Not run on any real host or computer (none were allowed).

## Decided in review (departures from the plan)

- **Permission:** deciding needs `hyperv.manage` at the host's site (a Technician sees proposals but cannot answer them). Reading
  needs `hyperv.view`. A link needs a step-up; Not this device and Unlink do not (they only lower what a VM can reach).
- **Candidates only:** Link accepts only a computer the server proposed. A computer found some other way is linked by the install
  flow (WP-A6) writing the row, not by hand.
- **Unlink is also a refusal:** the unlinked computer is added to `refused` so it is not proposed again at the next report.
- **One registry line** "EasyRMM device…" (tier 1) opens a dialog that handles proposal, link and nothing-to-propose, instead of
  separate Link and Unlink lines that would need the link state in the registry.
- **Purge only on a whole inventory.** The plan says rows unseen for 7 days are purged; run on every report they would also remove
  rows of a host that was offline for a week the moment it reports a partial list. It is done only when the host has just reported
  every VM.
- **Tab always shown** to who holds `hyperv.view` at the level; the empty state says so. A site-less group has no tab.
- **One extra read on a computer's page:** the Overview asks `/devices/{id}/hyperv/guest-link` for a person who holds
  `hyperv.view` and a computer with an agent.
- The table has `site_id` (the host's), which the plan's column list did not name; RLS needs it.
- Added `link_basis`, `evidence` and `refused` columns beyond the plan's list.

## For WP-A6 and the integrator

- The install flow writes the link by updating `hyperv_guests` (`link_state = 'linked'`, `guest_device_id`, `link_basis =
  'install_token_unconfirmed'` or `'install_token_confirmed'`, `decided_at`). The hook keeps `linked` rows as they are. There is no
  Go helper for this yet, so none is dead code.
- Ending a session when a link is removed is not done: Open sessions keep running; a new open checks the link live.
- `HVACCESS_FOLLOWUPS` item "`SQLGuests` waits for WP-G" is closed by this branch.
- The reachability panel and the guest RDP dialog still take a typed account only; using the linked computer's saved credential is
  WP-A5/A6's change.
- Shared hunks: `server/internal/app/app.go` (a `HyperVGuests` field, its construction, the record call in the Hyper-V result
  hook, and the route registration), `vmRegistry.ts` (one spread), `levelTabs.tsx` (one entry), `DeviceDetailPage.tsx` (one hook and
  one spread), `Machines.tsx` and `Summary.tsx`, and the existing `hyperv.test.tsx` and `vmaccess.test.tsx` (two routes, one slice).

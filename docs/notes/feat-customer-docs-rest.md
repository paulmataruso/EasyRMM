# feat/customer-docs-rest: ADR-0066 slices 1 (pages), 3, 4, 5, 6 and 7

Branch `feat/customer-docs-rest`, from main at v1.0.0-rc.13. First three
commits: slices 3, 5 and 6; then pages and restricted pages, then credentials,
searchable custom field values and the notices, then the console and docs.
Migrations `94301_` to `94303_` (the first run) and `95301_` to `95305_` (this
run: pages, restricted pages, credentials, field value terms, quota notices).
The orchestrator renumbers; they must stay in this order, since `94302` and
`94303` add unique keys to `assets` and `contacts` that `94301` and later slices
rely on, `95302` replaces policies made in `95301`, and `95303` and `95304`
change the terms table's check in turn.

## For the changelog

* **Files kept with a customer (slice 3).** Contracts, diagrams and photos can
  be attached to an asset, a site or an organization: PDF, pictures, Office,
  OpenDocument, Visio, draw.io and text files up to 25 MiB, checked by ending
  and by contents. Files are stored in the database in 1 MiB chunks, are
  served only as downloads, get a thumbnail when they are PNG, JPEG or GIF, and
  go to a 30-day trash. Each organization has a quota (1 GiB) and the server a
  limit (20 GiB), both changed on the Files tab by Super Administrators. A
  download writes its audit record first and then streams with no transaction
  open between chunks.
* **Network documentation (slice 5).** VLANs, subnets (gateway, DNS, static or
  DHCP with range and server), assigned addresses and the provider, circuit,
  speed, static addresses and contract end of internet connections, on a new
  Network tab at organization and site. A subnet shows the managed devices
  that report an address in it, read from their inventory.
* **Custom fields and CSV import (slice 6).** Shared and per-organization
  custom fields (text, number, date, yes or no, choice, web address) on
  organizations, sites, contacts and assets. Import and export of contacts and
  assets as CSV, with a dry run, row-by-row problems and one transaction.
* Deleting a site or organization now confirms files, VLANs, subnets,
  addresses and pages with the rest of its documentation.
* **Documentation pages (slice 1, pages).** Pages in Markdown or plain text at an
  organization, a site and a device, on a new Documentation tab at each. Every
  save is a version (a person's saves within ten minutes are one), a save names
  the version it was made from and a stale one is refused with both texts shown.
  History with a diff, restore, redaction (one version or all earlier ones of
  chosen pages), a 30-day trash, move between an organization and its sites, a
  secret warning on lines that look like passwords, keys and tokens, files
  hung off a page (and pictures shown from it), search over pages, custom field
  values and credential names with excerpts, and an Organization
  Administrator's export of an organization's documentation as a ZIP.
* **Restricted pages (slice 4).** A Site Administrator or above marks a page
  restricted; row-level security hides it, its versions, files and search terms
  from everyone else, and each read of it is recorded. New permission
  `doc.view_restricted`.
* **Credentials (slice 7).** Logins, licence keys and Wi-Fi keys at an
  organization or a site, their secrets sealed in the keystore under a key
  pair of its own for each organization. Showing or copying one needs a second
  factor and a reason, is limited (20 in ten minutes a person, 200 an hour an
  organization, with a notice to administrators), and is one audit record
  written in the keystore's transaction. New permission `doc.credential_reveal`
  (Technician and above) and a Credentials tab at organizations and sites.
* **Storage notices.** At 80% and 100% of an organization's quota, email to its
  administrators and the Super Administrators; the same for the server's limit
  to the Super Administrators.
* **Custom fields.** Values are searchable and are set through each record's own
  `PATCH`; **the old `PUT /custom-field-values` route is gone** (upgrade note
  for API users). `GET` stays.

New permissions: `doc.view_restricted`, `doc.credential_reveal`. New audit actions: `doc_attachment.upload`,
`.download`, `.delete`, `.restore`, `.purge`; `organization.documentation_quota_update`;
`settings.documentation_limit_update`; `network_vlan.*`, `network_subnet.*`,
`ip_assignment.*`, `asset.connection_update`; `custom_field.create`, `.update`,
`.delete`, `.values_update`; `contact.import`, `asset.import`; `doc.export`;
`doc_page.create`, `.update`, `.move`, `.delete`, `.restore`, `.purge`,
`.empty_trash`, `.restrict`, `.unrestrict`, `.view_restricted`,
`.redact_revision`, `.redact_history`; `credential.create`, `.update`,
`.delete`, `.reveal`, `.copy`; the keystore's `keystore.org_key_created` now
also for credential keys.
Operator guides: `docs/operations/customer-files.md`,
`network-documentation.md`, `custom-fields-and-import.md`,
`documentation-pages.md`, `credentials.md`. ADR-0081 has an amendment for the
second kind of record. `THIRD_PARTY_NOTICES.md` lists `react-markdown` and
`remark-gfm`.

## Proven, and where

All on the disposable PostgreSQL 18 test database and in jsdom; nothing on a
real computer or the owner's host.

* Server integration tests (`docs`, `app`): upload and download round trip
  through three chunks; the type allow-list both ways; thumbnails; quota and
  deployment limit, including four uploads racing for room for one; the
  per-person and per-process slots; **no transaction open and the audit log
  not held while a slow client reads** (checked from a second connection in
  the middle of a stream); a missing or altered chunk stops the stream before
  the last chunk; trash, restore and purge give the space back; the usage
  falls when a site is deleted (a foreign key's cascade); site-scoped and
  other-organization callers; the database refuses another organization's
  asset, site or subnet; address-in-subnet trigger; devices-in-subnet from
  inventory; custom field types, keys, shared versus own, permissions; import
  and export round trips, the dry run changes nothing, one record of counts,
  nothing kept when any row is in error, 5,000 rows.
* API tests through the real router (`app`): headers of a download
  (`application/octet-stream`, `nosniff`, `default-src 'none'; sandbox`,
  `no-store`, RFC 6266 file name), 413 and 429 paths, all new routes.
* Web (`vitest`, 1,336 tests pass; `tsc --noEmit` clean): Files tab, Storage
  card, Network tab, Custom fields tab and values card, import dialog.
* Measured: 25 rows of 1 MiB upload well inside the statement timeout;
  5,000 assets import in about 30 seconds (both the dry run and the real run).

## Proven, and where (this run)

All on the disposable PostgreSQL 18 test database and in jsdom; nothing on a
real computer or the owner's host, and no browser run (Playwright was not run).

* Server (`docs`, integration): coalescing within ten minutes and not across
  people; stale saves refused; revisions, restore, redaction (not the current
  revision, only Organization Administrators, never twice; the runtime role
  cannot update a revision); the secret warning (lines, not text; the same
  line not raised again; never in terms); scopes (site-scoped people read their
  sites' pages and not the organization's, other organizations nothing); move,
  trash, empty, the sweeper, the usage coming back; device pages and the
  database's refusal of another organization's device; search (every word, titles
  first, excerpt markers, scopes, query rules, `EXPLAIN` as the application role
  shows the terms index and no sequential scan); restricted pages through the
  page, list, search, revisions, files and downloads, and unrestricting; the ZIP's
  names and contents; quota notices at 80%, at 100%, not repeated, forgotten when
  usage falls, deployment's to Super Administrators only.
* Server (`keystore`, integration, with a real keystore process on a real
  socket): create, read-only view without the user name, no step-up, no
  reason, the secret through every path (list, get, audit, terms, record, sealed
  table) searched for and not found, replacing a secret, reconciliation with no
  alert, delete leaving nothing; another organization sees nothing and leaves no
  record; limits and the single notice; denial records bounded; a record sealed
  for one credential does not open for another; credential reads do not use up
  recovery-key reads. `keystored` unit test: its own key, counter and log line,
  and the KEK re-wrap of a credential key.
* API (`app`, through the real router): the secret warning with line numbers and
  no text, stale save, search with control-character markers, the ZIP and its
  headers, credentials with no keystore (503, nothing stored), every new route's
  error paths, custom fields through `PATCH` (a refused value changes nothing)
  and found by search.
* Web (`vitest`, 1,380 tests, `tsc --noEmit` clean): link and image rules of the
  Markdown renderer, HTML shown as text, excerpts, line diff, pages (list,
  create, secret warning, stale save with both texts, leave-with-changes prompt,
  toolbar and preview, history/diff/restore/redact, search, trash, export), device
  tab, credentials (no secret in the page, 30-second hide, copy without showing,
  second click, errors, read-only view, add/edit/delete).

## Not done

* **Password manager references** (slice 1's third pull request) and the move of
  organization and site `notes` into pages (the `notes` columns and API fields
  stay). The secret warning covers pages only, not contacts' notes, places or
  assets' notes.
* **Page links to assets** (`PUT /pages/{id}/links`, slice 2's page links);
  credentials link to assets and pages, pages do not yet link to assets.
* **Asset attachments in the export** and assets in the ZIP: assets are exported
  as CSV as before.
* **Rotating an organization's credential key** (re-sealing every record) and the
  keystore's encrypted export of an organization's credentials. The KEK's re-wrap
  covers credential keys.
* **A page's save is refused at 100% of the quota**, as an upload is, not allowed
  on to 110% as the ADR said.
* **No browser or real-keystore-host test.** The copy button's behaviour after
  the read's round trip in Firefox and Safari is the ADR's "to be confirmed"; the
  console falls back to a second click (`Copy now`) when the write is refused.
* **No Playwright spec** was added for the new tabs.
* `internet_connection` assets can be made on the Assets tab; the Network tab
  edits their built-in fields but does not create them.

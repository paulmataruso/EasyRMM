# feat/customer-docs-rest: ADR-0066 slices 3, 5 and 6

Branch `feat/customer-docs-rest`, from main at v1.0.0-rc.13. Three commits, one
per slice. Migrations `94301_`, `94302_` and `94303_` (the orchestrator
renumbers; they must stay in this order, since 94302 and 94303 add unique keys
to `assets` and `contacts` that 94301 and later slices rely on).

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
* Deleting a site or organization now confirms files, VLANs, subnets and
  addresses with the rest of its documentation.

New permissions: none (`doc.view`, `doc.manage`, `org.manage`,
`settings.manage` as the ADR says). New audit actions: `doc_attachment.upload`,
`.download`, `.delete`, `.restore`, `.purge`; `organization.documentation_quota_update`;
`settings.documentation_limit_update`; `network_vlan.*`, `network_subnet.*`,
`ip_assignment.*`, `asset.connection_update`; `custom_field.create`, `.update`,
`.delete`, `.values_update`; `contact.import`, `asset.import`; `doc.export`.
Operator guides: `docs/operations/customer-files.md`,
`network-documentation.md`, `custom-fields-and-import.md`.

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

## Not done

* **Slice 4, restricted pages.** Needs pages (`doc_pages`), which are not
  built: slice 1's second and third pull requests (pages, revisions, search,
  references) never landed, only the customer record. Nothing to restrict yet.
  The attachment table is ready to inherit a page's restriction through
  `EXISTS` once pages exist.
* **Slice 7, credentials.** Needs the keystore's credential records, written
  from the console under a key pair of their own, which is a change to the
  keystore's ADR (the ADR's own request to it), and step-up. Neither exists.
* **Page attachments.** `page:{id}` is not a subject yet, for the same reason
  as slice 4. Attachments are also not in a documentation export (there is
  none yet) and not in search.
* **Quota notices.** The 80% and 100% notices to administrators (ADR-0053) for
  the organization's quota and the server's limit are not sent; the console
  shows the meters and a message when full.
* **Custom field values are not searched** (no terms table yet) and are not
  inside each subject's `PATCH`, only through `/custom-field-values`.
* **Browser check of `<img>` with `attachment`.** Not needed: previews answer
  `inline` for PNG, JPEG, GIF and WebP only, with the picture's own type,
  `nosniff` and a sandboxing policy. No Playwright spec was added.
* `internet_connection` assets can be made on the Assets tab; the Network tab
  edits their built-in fields but does not create them.
* Per-package coverage floors: see the report; the integration profile was
  measured before pushing.

# ADR-0141: Universal search

* Status: Accepted (2026-12-26); built.
* Related: [ADR-0066](0066-customer-documentation-and-assets.md) (the documentation search, which stays as it is).

## Context
The owner asked for a universal search on all pages. `GET /api/v1/search` covers only documentation, and only from
the Documentation tab.

## Decision

1. **One box everywhere.** A search button in the top bar opens a dialog; Ctrl+K, Cmd+K and "/" (outside a text
   field) open it from any page inside the console's frame. "/" no longer focuses a list's own filter. Remote
   sessions and pop-out editors keep the whole keyboard, and a terminal keeps Ctrl+K.
2. **A second endpoint.** `GET /api/v1/search/all` returns results grouped by kind, at most 8 of a kind with a
   count of the rest (counted up to 200). `GET /api/v1/search` and its callers are unchanged.
3. **No access rules of its own.** Organizations, sites, scripts, users, pages and custom fields are read through
   the services behind their own lists. The other kinds are read under the same row-level security and the same
   permission check, row by row, as their lists.
4. **Kinds.** Devices (name, hostname, serial number, IP address; not Quick Assist devices), organizations,
   sites, device groups, scripts (name, description), jobs (script name), unresolved alerts (name, device),
   documentation pages and custom field values (as ADR-0066 searches them: words of at least three letters),
   credentials and password manager references (name), contacts (name, e-mail), assets (name, model, serial
   number, tag), users (name, e-mail). The console's own pages and settings are matched in the browser.
5. **Nothing secret.** No sealed secret, password hash, script or job body, argument, output, note or credential
   address is matched or returned. A credential's user name is matched and shown only to holders of
   `doc.credential_reveal` at its level: otherwise a match would confirm a guess at it.
6. **The organization in view comes first.** The console sends the organization, site, group or device in the
   address; "This organization only" drops other organizations' results and keeps what belongs to none, such as
   shared scripts.
7. **Recent results** are kept in the browser, for each account: IDs and labels, no details.
8. **Not audited.** A search shows names only; opening a record is audited where reading it already is.
9. **No new indexes.** The tables are under row-level security, and PostgreSQL does not use an index for `ILIKE`
   or `strpos` (not leakproof) below a security policy, so trigram indexes would not be read.

## Consequences
The last logged-on user is not searched: EasyRMM does not store it. A search scans the caller's devices, assets,
contacts, credentials and job names; if that becomes slow, the answer is a term table like the documentation
search's, not a trigram index.

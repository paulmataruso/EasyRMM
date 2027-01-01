# ADR-0144: Instant Support, a break-fix front door for Quick Assist

* Status: Accepted (2027-01-01). Built; proven on the test database's
  integration suite. Untried on a real end user's computer until the owner's
  host serves it.
* Asked for by the owner on 2027-01-01 (binding): "For the quick asssit
  module, I suport a lot of break fix clients. I would like a landing page
  that I can send those clients to, to start remote support. It would be
  really awesome if most of it could be done though the browser, if they do
  have to donwload someething, I want it to be as small as possable. ... My
  inspiration is coming from like teamviwer quicksupport. This is a seperate
  product from the normal quick assist." He then said, of reusing Quick
  Assist, "Yah you can reuse anything from that if you need to." On the data
  model he was explicit (binding): "quick support via the public webpage,
  should not goto any org. It should just be listed under Requests. The app
  logic will need to detect if the agent request came from the public page. or
  it came form a geneatretd link. As only the generated links one got an org."
  He then chose: public requests show in "A Requests group on the Quick Assist
  page"; "Anyone who can use Quick Assist" may see and accept them; and an
  accepted request "Stays under Requests; tech can assign it to an org later."
  Everything below that is not his words is the writer's call, marked
  *decided in build*.
* Builds on: [ADR-0080](0080-quick-assist.md) and
  [ADR-0095](0095-quick-assist-remote-engines.md) (the Quick Assist link,
  ticket, run-once runner and engines this reuses wholesale),
  [ADR-0020](0020-windows-agent.md)/[ADR-0049](0049-operators-sign-windows-agents.md)
  (code signing on hold, so the runner is unsigned),
  [ADR-0007](0007-hash-chained-audit-log.md) (audit),
  `server/internal/devscope`, the `notices` table and its notification rules.

## Context

Quick Assist (ADR-0080) already does the hard part: a consent-gated, run-once
program that installs nothing, shows a six-digit code, and gives a technician
the screen until the window closes. But it begins with a technician: the
technician makes a link in the console and sends it to one person. A break-fix
shop fields calls from people it has no link for yet. The owner wants a
standing page he can publish once — on a website, in an email signature, on a
"Get help" button — that a caller opens themselves to start a session, the way
TeamViewer QuickSupport works. He calls it a separate product from Quick
Assist, and he wants the download as small as it can be.

## Decision

Instant Support is a thin front door onto the Quick Assist engine, not a second
engine. It adds a standing public page and a one-step start; everything after
the user clicks is Quick Assist unchanged.

* **One public page, server-wide** (*decided in build*, mirroring the
  one-brand Quick Assist model): `GET /support`, a branded landing page served
  by the same standalone template machinery as the Quick Assist page, under its
  own relaxed CSP (`img-src 'self'` for the shared logo, `form-action 'self'`
  for its form, nothing else). It shows the shared Quick Assist splash
  branding — no separate logo upload — plus an administrator-set headline and
  message, and a short "who are you" form.
* **The start is one POST.** `POST /support/start` carries the caller's
  self-reported identity (name, company, phone, issue) and the chosen system. The
  server mints one Quick Assist *one-time* link, already in state `used`, never
  a test link, flagged `portal`, with the identity written onto the link row; it
  signs that link's ticket and returns the same run-once runner with the ticket
  appended as its trailer. The download is therefore byte-for-byte the Quick
  Assist runner — the smallest program there is, because it is the one that
  already exists. No second binary is built.
* **A public request belongs to no customer organization** (the owner's rule).
  A Quick Assist link always has an organization — the column is `NOT NULL` and
  under row-level security — so rather than fight the schema with a nullable
  org, the portal mints its links under one hidden holding organization,
  `RequestsOrg` (a fixed UUID, created lazily under the system scope, marked
  `organizations.system = true`). That flag keeps it out of the org list, the
  pickers and search; the existing Quick Assist device isolation keeps its
  devices out of billing, reports, the device tree and automations. The `portal`
  flag on the link is the detector the owner described: a session whose link is
  `portal` is a public-page request and is worked from the Requests queue; a
  session on any other link came from a generated link and keeps its real
  organization. The holding org is a storage device, never shown as a customer.
* **Identity rides the link, not the wire.** Because the identity is columns on
  the signed link, not a field the runner echoes, the caller cannot alter it
  after the fact, and the session the runner enrolls inherits it. The console
  shows it on the request in the Requests group and in the accept dialog —
  named, never trusted: the page and the dialog both say to treat it as the
  caller's own words and to call the number back to verify.
* **Anyone who works Quick Assist works the Requests queue.** Because a public
  request belongs to the hidden holding org that no one is scoped to, it is
  authorized not per-organization but on the Quick Assist permission *anywhere*:
  `ListRequests`, the waiting-badge count, and every action (accept, decline,
  end, takeover) route a portal session through `CanAnywhere` instead of the
  per-org check a generated-link session uses. So a technician scoped only to a
  customer org still sees and accepts public requests, while a user with no
  Quick Assist right anywhere sees none. After acceptance the session stays a
  request; the existing install-and-move flow can later place the device in a
  real organization.
* **Nothing is left behind by an idle download.** The session and the
  technician's alert appear only when the runner actually enrolls after the user
  consents, exactly as for a Quick Assist download. A page visitor who never
  runs the program leaves only an unused one-time link that expires.
* **The technician is told.** The live surface is the Requests group and its
  waiting-badge count, both visible to any Quick Assist user the moment a
  request enrolls. On enrollment of a portal link, Enroll also opens a
  `quick_assist_request` notice under the holding org (guarded by
  `devscope.Allowed`, the same guard as every other automatic action); a
  platform-wide notice rule can carry it further, though a rule scoped to
  customer orgs will not match the holding org — the queue and the badge, not
  the notice, are the guaranteed path.
* **Off by default; enabling is the acknowledgment.** The portal is a JSON row
  in `settings` (`quickassist.portal`), edited only with the platform-wide
  `settings.manage` permission, like the Quick Assist branding. It carries an
  enabled flag, a headline and a message — no organization to choose. It is off
  until an administrator turns it on. Turning it on is the administrator's
  acknowledgment that the same unsigned runner now goes to self-selected
  callers — which is why portal links are forced non-test (a test link could
  never be accepted; ADR-0080's test rule requires the accepter to be the link's
  creator, and the portal has none).

## Consequences

* **It looks like a tech-support scam, because that is the shape of the
  thing.** A standing page that hands a stranger a remote-control program is
  what a scammer runs too. We cannot design that away, only narrow it: the page
  leads with "only continue if *you* contacted us," names the provider's brand
  (the Quick Assist branding title, or "your IT provider" when none is set),
  the runner still requires explicit consent and still shows a code the caller
  reads out, and the whole session is audited. The owner's break-fix model is
  exactly the legitimate version of this flow.
* **SmartScreen still warns.** Signing is on hold (ADR-0020/0049), so the
  unsigned runner trips SmartScreen and the browser's download warning. The page
  says so plainly and tells the caller to verify the server address shown in the
  program. When signing lands, this improves with no portal change.
* **macOS is not served.** The Quick Assist runner is Windows and Linux only,
  so the portal is too. No new gap; the same one.
* **Single page, no organization** (the owner's rule). One server-wide portal,
  filing every public request into the org-less Requests queue, matches the
  owner's ask and the one-brand Quick Assist precedent. Per-site pages, a PIN
  gate, or a separate portal brand are future work, not P1.
* **Reversible.** Turning the portal off stops the page at once. The schema it
  mints is five columns on `quick_assist_links` (the `portal` flag and the four
  intake fields), one `system` flag on `organizations`, one lazily-created
  hidden holding org, and one settings row.
